//! Pie charts and Gantt charts.
const std = @import("std");
const rd = @import("reader.sig");
const sc = @import("scene.sig");
const Error = rd.Error;
const Reader = rd.Reader;

pub const Work = struct {
    labels: sc.Labels,
    names: [64][]const u8,
    values: [64]f64,
    tasks: [400]Task,
};

// ── Pie ─────────────────────────────────────────────────────────────────────

pub fn pie(r0: Reader, k: *Work, m: sc.Measure, c: *sc.Scene) Error!void {
    var r = r0;
    k.labels.reset();
    var title: []const u8 = "";
    var show = false;
    var n: usize = 0;
    while (true) {
        r.blank();
        if (r.end()) break;
        const from = r.at;
        if (r.word("showData")) {
            show = true;
            continue;
        }
        if (r.word("title")) {
            title = r.line();
            continue;
        }
        if (r.word("accTitle") or r.word("accDescr")) {
            r.skipLine();
            continue;
        }
        const l = r.line();
        if (l.len == 0 or l[0] != '"') return r.badAt(from, "a part is written as \"name\" : number");
        const e = std.mem.findScalarPos(u8, l, 1, '"') orelse return r.badAt(from, "a quote is not closed");
        const after = std.mem.trim(u8, l[e + 1 ..], " \t;");
        if (after.len == 0 or after[0] != ':') return r.badAt(from, "a part is written as \"name\" : number");
        const v = std.fmt.parseFloat(f64, std.mem.trim(u8, after[1..], " \t")) catch return r.badAt(from, "this is not a number");
        if (!std.math.isFinite(v) or v < 0 or v > 1e15) return r.badAt(from, "a part must be 0 or more");
        if (n == k.names.len) return error.TooLarge;
        k.names[n] = l[1..e];
        k.values[n] = v;
        n += 1;
    }
    var sum: f64 = 0;
    for (k.values[0..n]) |v| sum += v;
    if (n == 0 or sum <= 0) return r.bad("the pie has no parts");
    const radius: f32 = 130;
    const top: f32 = if (title.len > 0) 40 else 0;
    const mid: sc.Point = .{ .x = radius, .y = top + radius };
    var at: f64 = 0;
    for (k.values[0..n], 0..) |v, i| {
        if (v == 0) continue;
        const a = at / sum;
        at += v;
        const b = at / sum;
        const first = c.n_points;
        if (v < sum) try c.point(mid.x, mid.y);
        const steps: usize = @intFromFloat(@ceil((b - a) * 90) + 1);
        for (0..steps + 1) |s| {
            const t: f32 = @floatCast((a + (b - a) * @as(f64, @floatFromInt(s)) / @as(f64, @floatFromInt(steps))) * 2 * std.math.pi);
            try c.point(mid.x + radius * @sin(t), mid.y - radius * @cos(t));
        }
        try c.since(first, .{ .kind = .area, .hub = mid, .fill = sc.Color.slice(i), .line = sc.ink(.back), .thick = 1.5 });
        if (b - a > 0.035) {
            const t: f32 = @floatCast((a + b) * std.math.pi);
            var buf: [16]u8 = undefined;
            try c.write(mid.x + radius * 0.68 * @sin(t), mid.y - radius * 0.68 * @cos(t), std.fmt.bufPrint(&buf, "{d:.0}%", .{(b - a) * 100}) catch unreachable, .{ .kind = .text, .size = 13, .bold = true, .fill = .own(0x15171C) });
        }
    }
    // The names beside it, in columns when there are many.
    const rows: usize = 12;
    var x: f32 = 2 * radius + 32;
    var i: usize = 0;
    while (i < n) {
        const e = @min(n, i + rows);
        var y = top + radius - @as(f32, @floatFromInt(@min(n, rows))) * 11 + 11;
        var wide: f32 = 0;
        for (i..e) |j| {
            try c.add(.{ .kind = .box, .x = x, .y = y - 6, .w = 12, .h = 12, .r = 3, .fill = sc.Color.slice(j) });
            const l = try k.labels.make(m, k.names[j], 13, false, 260);
            var w = l.w;
            if (l.count > 0) try k.labels.draw(c, .{ .first = l.first, .count = 1, .w = l.w, .h = l.pitch(), .size = l.size }, x + 20, y, .start, sc.ink(.text));
            if (show) {
                var buf: [40]u8 = undefined;
                const s = std.fmt.bufPrint(&buf, "[{d}]", .{k.values[j]}) catch "";
                try c.write(x + 26 + w, y, s, .{ .kind = .text, .size = 13, .fill = sc.ink(.dim_text), .anchor = .start });
                w += 6 + m.of(s, 13, false);
            }
            wide = @max(wide, w);
            y += 22;
        }
        x += 20 + wide + 24;
        i = e;
    }
    if (title.len > 0) try heading(k, m, c, title, x / 2);
    c.close(m, 14);
}

fn heading(k: *Work, m: sc.Measure, c: *sc.Scene, title: []const u8, x: f32) Error!void {
    const l = try k.labels.make(m, title, 16, true, 560);
    try k.labels.draw(c, l, x, 12 - (l.h - l.pitch()) / 2, .middle, sc.ink(.text));
}

// ── Gantt ───────────────────────────────────────────────────────────────────

const Task = struct {
    name: []const u8,
    id: []const u8,
    section: u16,
    start: f64,
    end: f64,
    active: bool = false,
    done: bool = false,
    crit: bool = false,
    milestone: bool = false,
};

const day = 86400.0;

const Gantt = struct {
    r: Reader,
    k: *Work,
    n: usize = 0,
    format: []const u8 = "YYYY-MM-DD",
    axis: []const u8 = "",
    weekends: bool = false,
    skip: [64]f64 = undefined,
    skips: usize = 0,
    skip_days: [7]bool = @splat(false),

    fn off(g: *const Gantt, t: f64) bool {
        const d = @floor(t / day);
        const wd: usize = @intFromFloat(@mod(d + 4, 7)); // 0: Sunday
        if (g.weekends and (wd == 0 or wd == 6)) return true;
        if (g.skip_days[wd]) return true;
        for (g.skip[0..g.skips]) |s| if (s == d) return true;
        return false;
    }
    /// The end of `length` seconds of work from `start`, without days off.
    fn spend(g: *const Gantt, start: f64, length: f64) f64 {
        if (!g.weekends and g.skips == 0 and std.mem.allEqual(bool, &g.skip_days, false)) return start + length;
        var t = start;
        var left = length;
        for (0..20000) |_| {
            if (g.off(t)) {
                t = (@floor(t / day) + 1) * day;
                continue;
            }
            if (left <= 0) return t;
            const rest = (@floor(t / day) + 1) * day - t;
            if (left <= rest) return t + left;
            left -= rest;
            t += rest;
        }
        return t + left;
    }
    fn find(g: *const Gantt, id: []const u8) ?*const Task {
        for (g.k.tasks[0..g.n]) |*t| if (t.id.len > 0 and std.mem.eql(u8, t.id, id)) return t;
        return null;
    }
    fn moment(g: *Gantt, s: []const u8, first: bool) ?f64 {
        for ([_][]const u8{ "after ", "until " }, 0..) |w, k| if (std.mem.startsWith(u8, s, w)) {
            var best: ?f64 = null;
            var it = std.mem.tokenizeAny(u8, s[w.len..], " \t");
            while (it.next()) |id| {
                const t = g.find(id) orelse return null;
                best = if (best) |b| (if (k == 0) @max(b, t.end) else @min(b, t.start)) else if (k == 0) t.end else t.start;
            }
            return best;
        };
        _ = first;
        return date(s, g.format);
    }

    fn task(g: *Gantt, line: []const u8, section: u16, from: usize) Error!void {
        const c = std.mem.findScalar(u8, line, ':') orelse return g.r.badAt(from, "a task is written as name : details");
        if (g.n == g.k.tasks.len) return error.TooLarge;
        var t: Task = .{ .name = std.mem.trim(u8, line[0..c], " \t"), .id = "", .section = section, .start = 0, .end = 0 };
        var parts: [3][]const u8 = undefined;
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, line[c + 1 ..], ',');
        while (it.next()) |raw| {
            const p = std.mem.trim(u8, raw, " \t;");
            if (std.mem.eql(u8, p, "crit")) t.crit = true else if (std.mem.eql(u8, p, "active")) t.active = true else if (std.mem.eql(u8, p, "done")) t.done = true else if (std.mem.eql(u8, p, "milestone")) t.milestone = true else if (std.mem.eql(u8, p, "vert")) {} else {
                if (n == 3) return g.r.badAt(from, "a task has too many details");
                parts[n] = p;
                n += 1;
            }
        }
        if (n == 0 or parts[n - 1].len == 0) return g.r.badAt(from, "a task needs a length or an end");
        const previous: f64 = if (g.n > 0) g.k.tasks[g.n - 1].end else 0;
        if (n == 3) t.id = parts[0];
        if (n == 1) {
            if (g.n == 0 and span(parts[0]) != null) return g.r.badAt(from, "the first task needs a beginning");
            t.start = previous;
        } else if (g.moment(parts[n - 2], true)) |x| t.start = x else {
            if (n == 3 or g.n == 0) return g.r.badAt(from, "the beginning of this task cannot be read");
            t.id = parts[0];
            t.start = previous;
        }
        const last = parts[n - 1];
        while (g.off(t.start) and t.start < 1e14 and !t.milestone and span(last) != null) t.start = (@floor(t.start / day) + 1) * day;
        t.end = if (span(last)) |s| g.spend(t.start, s) else g.moment(last, false) orelse return g.r.badAt(from, "the end of this task cannot be read");
        if (!std.math.isFinite(t.end) or t.end > 1e13 or t.start < -1e13) return g.r.badAt(from, "this time is too far away");
        if (t.end < t.start) return g.r.badAt(from, "this task ends before it begins");
        g.k.tasks[g.n] = t;
        g.n += 1;
    }
};

/// "3d", "2.5w", "12h", "30m", "10s", "500ms", "1M", "1y"
fn span(s: []const u8) ?f64 {
    var i: usize = 0;
    while (i < s.len and (std.ascii.isDigit(s[i]) or s[i] == '.')) i += 1;
    if (i == 0 or i > 12) return null;
    const v = std.fmt.parseFloat(f64, s[0..i]) catch return null;
    const units = .{ .{ "ms", 0.001 }, .{ "s", 1.0 }, .{ "m", 60.0 }, .{ "h", 3600.0 }, .{ "d", day }, .{ "w", 7 * day }, .{ "M", 30 * day }, .{ "y", 365 * day } };
    inline for (units) |u| if (std.mem.eql(u8, s[i..], u[0])) return v * u[1];
    return null;
}

fn daysOf(y0: i64, m: i64, d: i64) f64 {
    const y = if (m <= 2) y0 - 1 else y0;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const doy = @divFloor(153 * (m + (if (m > 2) @as(i64, -3) else 9)) + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return @floatFromInt(era * 146097 + doe - 719468);
}
const Civil = struct { y: i64, m: usize, d: usize };
fn civil(days: f64) Civil {
    const z: i64 = @as(i64, @intFromFloat(days)) + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const m: usize = @intCast(if (mp < 10) mp + 3 else mp - 9);
    return .{ .y = yoe + era * 400 + @as(i64, if (m <= 2) 1 else 0), .m = m, .d = @intCast(doy - @divFloor(153 * mp + 2, 5) + 1) };
}

const months = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
const weekdays = [_][]const u8{ "sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday" };

/// Seconds since 1970 of `s` written as `format`.
fn date(s: []const u8, format: []const u8) ?f64 {
    var y: i64 = 1970;
    var mo: i64 = 1;
    var d: i64 = 1;
    var sec: f64 = 0;
    var at: usize = 0;
    var f: usize = 0;
    while (f < format.len) {
        const c = format[f];
        var n: usize = 0;
        while (f + n < format.len and format[f + n] == c) n += 1;
        f += n;
        if (std.mem.findScalar(u8, "YMDHhmsSxX", c) == null) {
            for (0..n) |_| {
                if (at >= s.len) break;
                if (s[at] != c and c != '-' and c != '/' and c != '.') return null;
                at += 1;
            }
            continue;
        }
        if (at >= s.len) break;
        if (c == 'M' and n >= 3) {
            for (months, 1..) |name, i| if (std.ascii.startsWithIgnoreCase(s[at..], name[0..3])) {
                mo = @intCast(i);
                at += if (n == 4 and std.ascii.startsWithIgnoreCase(s[at..], name)) name.len else 3;
                break;
            } else return null;
            continue;
        }
        const from = at;
        const most: usize = switch (c) { 'Y' => n, 'x', 'X' => 15, 'S' => 3, else => 2 };
        while (at < s.len and at - from < most and (std.ascii.isDigit(s[at]) or (c == 'X' and s[at] == '.'))) at += 1;
        if (at == from) return null;
        if (c == 'x' or c == 'X') {
            const v = std.fmt.parseFloat(f64, s[from..at]) catch return null;
            return if (c == 'x') v / 1000 else v;
        }
        const v = std.fmt.parseInt(i64, s[from..at], 10) catch return null;
        switch (c) {
            'Y' => y = if (n == 2) 2000 + v else v,
            'M' => mo = v,
            'D' => d = v,
            'H', 'h' => sec += @floatFromInt(v * 3600),
            'm' => sec += @floatFromInt(v * 60),
            's' => sec += @floatFromInt(v),
            else => {},
        }
    }
    if (at != s.len or mo < 1 or mo > 12 or d < 1 or d > 31 or y > 9999) return null;
    return daysOf(y, mo, d) * day + sec;
}

/// strftime's letters, those that are used for axes.
fn stamp(t: f64, format: []const u8, out: []u8) []const u8 {
    const days = @floor(t / day);
    const c = civil(days);
    const sec: usize = @intFromFloat(t - days * day);
    var n: usize = 0;
    var i: usize = 0;
    while (i < format.len) : (i += 1) {
        var buf: [16]u8 = undefined;
        var s: []const u8 = format[i .. i + 1];
        if (format[i] == '%' and i + 1 < format.len) {
            i += 1;
            var bare = false;
            if (format[i] == '-' and i + 1 < format.len) {
                i += 1;
                bare = true;
            }
            const two = "{d:0>2}";
            const num: ?usize = switch (format[i]) {
                'm' => c.m, 'd', 'e' => c.d, 'H' => sec / 3600, 'I' => (sec / 3600 + 11) % 12 + 1, 'M' => (sec / 60) % 60, 'S' => sec % 60, 'y' => @intCast(@mod(c.y, 100)),
                else => null,
            };
            const wd: usize = @intFromFloat(@mod(days + 4, 7));
            s = if (num) |v| (if (bare) std.fmt.bufPrint(&buf, "{d}", .{v}) else std.fmt.bufPrint(&buf, two, .{v})) catch unreachable else switch (format[i]) {
                'Y' => std.fmt.bufPrint(&buf, "{d}", .{c.y}) catch unreachable,
                'b' => months[c.m - 1][0..3],
                'B' => months[c.m - 1],
                'a' => ([_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" })[wd],
                'A' => ([_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" })[wd],
                'p' => if (sec >= 43200) "PM" else "AM",
                '%' => "%",
                else => "",
            };
        }
        if (n + s.len > out.len) break;
        @memcpy(out[n..][0..s.len], s);
        n += s.len;
    }
    return out[0..n];
}

pub fn gantt(r0: Reader, k: *Work, m: sc.Measure, c: *sc.Scene) Error!void {
    var g: Gantt = .{ .r = r0, .k = k };
    const r = &g.r;
    k.labels.reset();
    var title: []const u8 = "";
    var sections: u16 = 0;
    while (true) {
        r.blank();
        if (r.end()) break;
        const from = r.at;
        const l = r.line();
        if (rd.after(l, "title")) |x| {
            title = x;
        } else if (rd.after(l, "dateFormat")) |x| {
            g.format = x;
        } else if (rd.after(l, "axisFormat")) |x| {
            g.axis = x;
        } else if (rd.after(l, "excludes")) |x| {
            var it = std.mem.tokenizeAny(u8, x, ", \t");
            next: while (it.next()) |w| {
                if (std.ascii.eqlIgnoreCase(w, "weekends")) {
                    g.weekends = true;
                    continue;
                }
                for (weekdays, 0..) |d, i| if (std.ascii.eqlIgnoreCase(w, d)) {
                    g.skip_days[i] = true;
                    continue :next;
                };
                if (g.skips == g.skip.len) return error.TooLarge;
                g.skip[g.skips] = @floor((date(w, g.format) orelse return r.badAt(from, "this day cannot be read")) / day);
                g.skips += 1;
            }
            if (std.mem.allEqual(bool, &g.skip_days, true)) return r.badAt(from, "every day is left out");
        } else if (rd.after(l, "section")) |x| {
            if (sections == k.names.len) return error.TooLarge;
            k.names[sections] = x;
            sections += 1;
        } else if (rd.after(l, "tickInterval") != null or rd.after(l, "todayMarker") != null or rd.after(l, "includes") != null or rd.after(l, "weekday") != null or rd.after(l, "weekend") != null or std.mem.eql(u8, l, "inclusiveEndDates") or std.mem.eql(u8, l, "topAxis") or rd.after(l, "click") != null or rd.after(l, "accTitle") != null or rd.after(l, "accDescr") != null) {
            // (known, and without effect here)
        } else try g.task(l, sections, from);
    }
    if (g.n == 0) return r.bad("the chart has no tasks");
    const tasks = k.tasks[0..g.n];
    var lo = tasks[0].start;
    var hi = tasks[0].end;
    for (tasks) |t| {
        lo = @min(lo, t.start);
        hi = @max(hi, t.end);
    }
    if (hi - lo < 0.001) hi = lo + day;

    var names: f32 = 0;
    for (k.names[0..sections]) |s| names = @max(names, @min(170, m.of(s, 13, true)));
    const left: f32 = if (sections > 0) names + 24 else 8;
    const wide: f32 = 560;
    const top: f32 = if (title.len > 0) 40 else 4;
    const row: f32 = 26;
    const bottom = top + row * @as(f32, @floatFromInt(g.n)) + 6;
    const X = struct {
        lo: f64,
        f: f64,
        left: f32,
        fn of(x: @This(), t: f64) f32 {
            return x.left + @as(f32, @floatCast((t - x.lo) * x.f));
        }
    };
    const x: X = .{ .lo = lo, .f = wide / (hi - lo), .left = left };

    // Bands of the sections.
    if (sections > 0) {
        var i: usize = 0;
        while (i < g.n) {
            var e = i;
            while (e < g.n and tasks[e].section == tasks[i].section) e += 1;
            const y = top + row * @as(f32, @floatFromInt(i));
            const h = row * @as(f32, @floatFromInt(e - i));
            if (tasks[i].section % 2 == 1) try c.add(.{ .kind = .box, .x = 0, .y = y, .w = left + wide + 12, .h = h, .r = 4, .fill = sc.ink(.group) });
            if (tasks[i].section > 0) {
                const l = try k.labels.make(m, k.names[tasks[i].section - 1], 13, true, 170);
                try k.labels.draw(c, l, 8, y + @max(h, l.h) / 2, .start, sc.ink(.text));
            }
            i = e;
        }
    }
    // Lines of time at round steps, as many as have room.
    const steps = [_]f64{ 1, 5, 15, 60, 300, 900, 1800, 3600, 3 * 3600, 6 * 3600, 12 * 3600, day, 2 * day, 7 * day, 14 * day, 30.4375 * day, 91.3125 * day, 365.25 * day, 5 * 365.25 * day, 50 * 365.25 * day, 1000 * 365.25 * day, 40000 * 365.25 * day };
    var step = steps[steps.len - 1];
    const axis = if (g.axis.len > 0) g.axis else if (hi - lo < 2 * day) "%H:%M" else if (hi - lo > 700 * day) "%Y-%m" else "%Y-%m-%d";
    var buf: [48]u8 = undefined;
    const label_w = m.of(stamp(lo, axis, &buf), 11, false) + 18;
    for (steps) |s| if (s * x.f >= label_w) {
        step = s;
        break;
    };
    var t = if (step >= 7 * day and step < 30 * day) @ceil((lo + 3 * day) / step) * step - 3 * day else @ceil(lo / step) * step;
    var guard: usize = 0;
    while (t <= hi + step * 0.001 and guard < 200) : (guard += 1) {
        var here = t;
        if (step > 30 * day) {
            // The first of the month nearest.
            const q = civil(@round(t / day) + 14);
            here = daysOf(q.y, @intCast(q.m), 1) * day;
        }
        if (here >= lo and here <= hi) {
            const px = x.of(here);
            try c.segment(px, top, px, bottom, .{ .kind = .line, .line = sc.ink(.grid), .thick = 1 });
            try c.write(px, bottom + 11, stamp(here, axis, &buf), .{ .kind = .text, .size = 11, .fill = sc.ink(.dim_text) });
        }
        t += step;
    }
    for (tasks, 0..) |a, i| {
        const y = top + row * @as(f32, @floatFromInt(i)) + 3;
        const h = row - 6;
        const x0 = x.of(a.start);
        const x1 = @max(x0 + 3, x.of(a.end));
        var like: sc.Shape = .{ .kind = .box, .fill = sc.ink(if (a.crit) .crit else if (a.done) .done else if (a.active) .strong else .node), .line = sc.ink(if (a.done) .group_line else .node_line), .thick = 1 };
        if (a.crit and (a.done or a.active)) like.thick = 2;
        const l = try k.labels.make(m, a.name, 12, false, 100000);
        if (a.milestone) {
            const mx = (x0 + x.of(a.end)) / 2;
            const d = h / 2;
            try c.area(&.{ .{ .x = mx, .y = y }, .{ .x = mx + d, .y = y + d }, .{ .x = mx, .y = y + h }, .{ .x = mx - d, .y = y + d } }, .{ .x = mx, .y = y + d }, like);
            try k.labels.draw(c, l, mx + d + 6, y + h / 2, .start, sc.ink(.text));
            continue;
        }
        like.x = x0;
        like.y = y;
        like.w = x1 - x0;
        like.h = h;
        like.r = 4;
        try c.add(like);
        if (l.w + 10 <= like.w) {
            try k.labels.draw(c, l, (x0 + x1) / 2, y + h / 2, .middle, sc.ink(.text));
        } else if (x1 + l.w + 6 <= left + wide + 40 or x0 - l.w - 6 < left) {
            try k.labels.draw(c, l, x1 + 6, y + h / 2, .start, sc.ink(.text));
        } else try k.labels.draw(c, l, x0 - 6, y + h / 2, .end, sc.ink(.text));
    }
    if (title.len > 0) try heading(k, m, c, title, (left + wide) / 2);
    c.close(m, 14);
}

test "dates" {
    const t = std.testing;
    try t.expectEqual(@as(?f64, 0), date("1970-01-01", "YYYY-MM-DD"));
    try t.expectEqual(@as(?f64, 1388534400), date("2014-01-01", "YYYY-MM-DD"));
    try t.expectEqual(@as(?f64, 1388534400 + 3600 * 13 + 60 * 5), date("01/01/2014 13:05", "DD/MM/YYYY HH:mm"));
    try t.expect(date("2014-13-01", "YYYY-MM-DD") == null);
    try t.expect(date("hello", "YYYY-MM-DD") == null);
    var b: [40]u8 = undefined;
    try t.expectEqualStrings("Wed 01 Jan 2014 13:05", stamp(1388534400 + 3600 * 13 + 60 * 5, "%a %d %b %Y %H:%M", &b));
    try t.expectEqual(@as(?f64, 2 * day), span("2d"));
    try t.expect(span("d") == null and span("3q") == null);
}
