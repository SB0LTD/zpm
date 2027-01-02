//! When a scheduled task runs next, in a time zone with clock changes, and
//! what happens to runs that were missed.
//!
//! Times are wall-clock times. One that does not exist on a day (the clock
//! jumps over it) runs as much later as the jump is long; one that happens
//! twice runs the first time only.
//!
//! Runs of a task go through the policy with `unattended` set: what would
//! ask is refused. Only the owner may create or change tasks; an API key may
//! not (check the policy's `Actor` before `Task` is touched).
const std = @import("std");
const builtin = @import("builtin");
const services = @import("studio_services");
const json = @import("json.sig");
const sys = services.sys;
const text = services.text;

const day_s = 86400;
const mac = builtin.os.tag == .macos;

/// Seconds to add to UTC for the wall clock at a moment.
pub const Zone = struct {
    ctx: *const anyopaque,
    offset: *const fn (ctx: *const anyopaque, utc: i64) i64,

    pub fn local(self: Zone, utc: i64) i64 {
        return utc + self.offset(self.ctx, utc);
    }
    /// The moment a wall clock shows `wall`.
    pub fn moment(self: Zone, wall: i64) i64 {
        const before = self.offset(self.ctx, wall - day_s);
        const after = self.offset(self.ctx, wall + day_s);
        // The larger offset gives the earlier moment.
        for ([_]i64{ @max(before, after), @min(before, after) }) |o| if (self.offset(self.ctx, wall - o) == o) return wall - o;
        return wall - before;
    }
};

pub const Date = struct {
    year: i32,
    month: u8,
    day: u8,

    pub fn days(self: Date) i64 {
        const y: i64 = if (self.month <= 2) @as(i64, self.year) - 1 else self.year;
        const era = @divFloor(y, 400);
        const yoe = y - era * 400;
        const m: i64 = self.month;
        const doy = @divFloor(153 * (if (m > 2) m - 3 else m + 9) + 2, 5) + self.day - 1;
        return era * 146097 + yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy - 719468;
    }
    pub fn from(days_: i64) Date {
        const z = days_ + 719468;
        const era = @divFloor(z, 146097);
        const doe = z - era * 146097;
        const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
        const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
        const mp = @divFloor(5 * doy + 2, 153);
        const m = if (mp < 10) mp + 3 else mp - 9;
        return .{ .year = @intCast(yoe + era * 400 + @intFromBool(m <= 2)), .month = @intCast(m), .day = @intCast(doy - @divFloor(153 * mp + 2, 5) + 1) };
    }
    pub fn valid(self: Date) bool {
        return self.year >= 1970 and self.year <= 9999 and self.month >= 1 and self.month <= 12 and self.day >= 1 and self.day <= monthDays(self.year, self.month);
    }
};
pub fn monthDays(year: i32, month: u8) u8 {
    if (month == 2) return if (@mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0)) 29 else 28;
    return if (month == 4 or month == 6 or month == 9 or month == 11) 30 else 31;
}

pub const weekdays: u7 = 0b0011111;
pub const all_days: u7 = 0b1111111;

pub const Rule = struct {
    kind: enum { once, hourly, daily, weekly, monthly, interval } = .daily,
    /// Every so many hours (in a day's window), days, weeks, months, or, for
    /// `interval`, minutes counted from the start.
    every: u16 = 1,
    /// Wall-clock minutes after midnight.
    time: u16 = 9 * 60,
    /// hourly: the last minute of the window.
    until: u16 = 24 * 60 - 1,
    /// Bit 0 is Monday. For hourly, daily and weekly.
    days: u7 = all_days,
    /// monthly: 1-31; a shorter month uses its last day.
    month_day: u8 = 1,
    start: Date,
    /// The last day on which it may run.
    end: ?Date = null,

    pub fn problem(self: *const Rule) ?[]const u8 {
        if (!self.start.valid()) return "The start date is not valid.";
        if (self.end) |e| if (!e.valid() or e.days() < self.start.days()) return "The end date is before the start.";
        if (self.time >= 24 * 60 or self.until >= 24 * 60) return "The time is not valid.";
        if (self.every == 0) return "The repeat must be at least 1.";
        switch (self.kind) {
            .once => {},
            .hourly => {
                if (self.every > 24) return "Choose 1 to 24 hours.";
                if (self.until < self.time) return "The window ends before it begins.";
            },
            .daily, .weekly, .monthly => if (self.every > 99) return "Choose 1 to 99.",
            .interval => if (self.every < 5) return "Choose at least 5 minutes.",
        }
        if (self.kind != .monthly and self.kind != .once and self.kind != .interval and self.days == 0) return "Choose at least one day.";
        if (self.month_day < 1 or self.month_day > 31) return "Choose a day from 1 to 31.";
        return null;
    }

    /// The first run after `after` (UTC seconds); null when there is none.
    pub fn next(self: *const Rule, after: i64, zone: Zone) ?i64 {
        if (self.problem() != null) return null;
        const first = self.start.days();
        const last = if (self.end) |e| e.days() else first + 400 * 366;
        if (self.kind == .interval) {
            const begin = zone.moment(first * day_s + @as(i64, self.time) * 60);
            const step = @as(i64, self.every) * 60;
            const at = if (after < begin) begin else begin + (@divFloor(after - begin, step) + 1) * step;
            return if (@divFloor(zone.local(at), day_s) > last) null else at;
        }
        // From the day before: a run late in the day may still be to come.
        var d = @max(first, @divFloor(zone.local(after), day_s) - 1);
        // Weeks of 99 with one day, months of 99: within this many days.
        const stop = @min(last, d + 99 * 31 + 62);
        while (d <= stop) : (d += 1) {
            if (!self.on(d)) continue;
            var minute: i64 = self.time;
            while (true) {
                const at = zone.moment(d * day_s + minute * 60);
                if (at > after) return at;
                minute += @as(i64, self.every) * 60;
                if (self.kind != .hourly or minute > self.until) break;
            }
        }
        return null;
    }

    fn on(self: *const Rule, d: i64) bool {
        const first = self.start.days();
        // 1970-01-01 was a Thursday; Monday is 0.
        const weekday: u3 = @intCast(@mod(d + 3, 7));
        const chosen = (self.days >> weekday) & 1 != 0;
        return switch (self.kind) {
            .once => d == first,
            .hourly => chosen,
            .daily => chosen and @mod(d - first, self.every) == 0,
            // Weeks begin on Monday.
            .weekly => chosen and @mod(@divFloor(d + 3, 7) - @divFloor(first + 3, 7), self.every) == 0,
            .monthly => monthly: {
                const date: Date = .from(d);
                if (date.day != @min(self.month_day, monthDays(date.year, date.month))) break :monthly false;
                const months = (@as(i64, date.year) - self.start.year) * 12 + date.month - self.start.month;
                break :monthly @mod(months, self.every) == 0;
            },
            .interval => unreachable,
        };
    }
};

/// What to do about runs that came due while the computer was off.
pub const Missed = enum { skip, run_once };

pub const Outcome = enum { done, failed, time_limit, cancelled, interrupted, skipped };

pub const Task = struct {
    id: u64,
    rule: Rule,
    missed: Missed = .run_once,
    paused: bool = false,
    /// UTC seconds; null: no more runs.
    next_at: ?i64 = null,
    /// The run that has begun and not ended.
    running: bool = false,
    last_at: i64 = 0,
    last: ?Outcome = null,
    /// When this was last looked at.
    seen_at: i64 = 0,

    /// On time, though the timer was a little late.
    const grace = 5 * 60;

    pub const Due = union(enum) {
        nothing,
        /// Save the task, then run it. `late`: it makes up for `missed` runs.
        run: struct { planned: i64, late: bool, missed: u32 },
        /// Tell the user; nothing is run.
        skipped: u32,
        /// The last run is still going.
        busy,
    };

    /// After creating or changing the rule.
    pub fn plan(self: *Task, now: i64, zone: Zone) void {
        self.next_at = self.rule.next(now, zone);
        self.seen_at = now;
    }

    /// After the app starts: a run that was going when it ended.
    pub fn recover(self: *Task) bool {
        if (!self.running) return false;
        self.running = false;
        self.last = .interrupted;
        return true;
    }

    /// Look at the clock. The next run is fixed before this one starts, so
    /// a crash in the middle does not start it again.
    pub fn check(self: *Task, now: i64, zone: Zone) Due {
        // The clock was set back: what was planned may be far too late.
        if (now + 3600 < self.seen_at and self.next_at != null) self.next_at = self.rule.next(now, zone);
        self.seen_at = now;
        const planned = self.next_at orelse return .nothing;
        if (self.paused) {
            // Runs during a pause are not missed runs.
            if (planned <= now) self.next_at = self.rule.next(now, zone);
            return .nothing;
        }
        if (planned > now) return .nothing;
        if (self.running) return .busy;
        var latest = planned;
        var count: u32 = 1;
        while (count < 1000) {
            const n = self.rule.next(latest, zone) orelse break;
            if (n > now) break;
            latest = n;
            count += 1;
        }
        self.next_at = self.rule.next(@max(now, latest), zone);
        if (now - latest <= grace) {
            self.running = true;
            return .{ .run = .{ .planned = latest, .late = false, .missed = count - 1 } };
        }
        if (self.missed == .skip) {
            self.last = .skipped;
            return .{ .skipped = count };
        }
        self.running = true;
        return .{ .run = .{ .planned = latest, .late = true, .missed = count } };
    }

    /// "Run now"; false when it is running already.
    pub fn runNow(self: *Task) bool {
        if (self.running) return false;
        self.running = true;
        return true;
    }
    pub fn finished(self: *Task, now: i64, outcome: Outcome) void {
        self.running = false;
        self.last_at = now;
        self.last = outcome;
    }

    /// One JSON object for the store.
    pub fn encode(self: *const Task, zone_name: []const u8, out: []u8) error{Full}![]const u8 {
        var w = json.Writer.init(out);
        var id: [20]u8 = undefined;
        w.beginObject();
        w.field("id", std.fmt.bufPrint(&id, "{d}", .{self.id}) catch unreachable);
        w.field("zone", zone_name);
        w.field("kind", @tagName(self.rule.kind));
        inline for (.{ "every", "time", "until", "days", "month_day" }) |f| {
            w.key(f);
            w.int(@field(self.rule, f));
        }
        w.key("start");
        w.int(self.rule.start.days());
        if (self.rule.end) |e| {
            w.key("end");
            w.int(e.days());
        }
        w.field("missed", @tagName(self.missed));
        w.key("paused");
        w.boolean(self.paused);
        w.key("running");
        w.boolean(self.running);
        if (self.next_at) |n| {
            w.key("next");
            w.int(n);
        }
        w.key("last_at");
        w.int(self.last_at);
        if (self.last) |l| w.field("last", @tagName(l));
        w.key("seen");
        w.int(self.seen_at);
        w.endObject();
        return if (w.overflow) error.Full else w.bytes();
    }
    /// Null when the text is damaged; a task is never guessed.
    pub fn decode(raw: []const u8) ?Task {
        var buf: [40]u8 = undefined;
        var t: Task = .{ .id = 0, .rule = .{ .start = .{ .year = 1970, .month = 1, .day = 1 } } };
        t.id = std.fmt.parseInt(u64, word(raw, "id", &buf) orelse return null, 10) catch return null;
        t.rule.kind = std.meta.stringToEnum(@FieldType(Rule, "kind"), word(raw, "kind", &buf) orelse return null) orelse return null;
        inline for (.{ "every", "time", "until", "days", "month_day" }) |f|
            @field(t.rule, f) = std.math.cast(@FieldType(Rule, f), json.getInt(raw, f) orelse return null) orelse return null;
        t.rule.start = date(json.getInt(raw, "start") orelse return null) orelse return null;
        if (json.getInt(raw, "end")) |e| t.rule.end = date(e) orelse return null;
        t.missed = std.meta.stringToEnum(Missed, word(raw, "missed", &buf) orelse return null) orelse return null;
        t.paused = json.getBool(raw, "paused") orelse return null;
        t.running = json.getBool(raw, "running") orelse return null;
        t.next_at = json.getInt(raw, "next");
        t.last_at = json.getInt(raw, "last_at") orelse return null;
        if (word(raw, "last", &buf)) |l| t.last = std.meta.stringToEnum(Outcome, l);
        t.seen_at = json.getInt(raw, "seen") orelse return null;
        return if (t.rule.problem() == null) t else null;
    }
    fn word(raw: []const u8, key: []const u8, out: []u8) ?[]const u8 {
        const v = json.get(raw, key) orelse return null;
        return if (v.len > out.len) null else json.string(v, out);
    }
    fn date(d: i64) ?Date {
        return if (d < 0 or d > 2_900_000) null else .from(d);
    }
};

/// The zones of this system. Names are Windows' own on Windows ("Israel
/// Standard Time") and those of the IANA list on a Mac ("Asia/Jerusalem").
pub const SystemZone = if (mac) @import("schedule_mac.sig").SystemZone else WindowsZone;

// ── Windows time zones ──

const SystemTime = extern struct { year: u16 = 0, month: u16 = 0, weekday: u16 = 0, day: u16 = 0, hour: u16 = 0, minute: u16 = 0, second: u16 = 0, ms: u16 = 0 };
const DynamicZone = extern struct {
    bias: i32,
    standard_name: [32]u16,
    standard_date: SystemTime,
    standard_bias: i32,
    daylight_name: [32]u16,
    daylight_date: SystemTime,
    daylight_bias: i32,
    key: [128]u16,
    no_daylight: u8,
};
extern "advapi32" fn EnumDynamicTimeZoneInformation(u32, *DynamicZone) callconv(.winapi) u32;
extern "kernel32" fn GetDynamicTimeZoneInformation(*DynamicZone) callconv(.winapi) u32;
extern "kernel32" fn SystemTimeToTzSpecificLocalTimeEx(*const DynamicZone, *const SystemTime, *SystemTime) callconv(.winapi) c_int;

/// A zone by its Windows name, such as "Israel Standard Time", with the
/// rules of each year as Windows knows them.
pub const WindowsZone = struct {
    info: DynamicZone = undefined,

    /// Empty name: this computer's zone now.
    pub fn open(self: *WindowsZone, name_: []const u8) error{NoSuchZone}!void {
        if (name_.len == 0) {
            if (GetDynamicTimeZoneInformation(&self.info) == 0xFFFF_FFFF) return error.NoSuchZone;
            return;
        }
        var i: u32 = 0;
        while (i < 1000 and EnumDynamicTimeZoneInformation(i, &self.info) == 0) : (i += 1) {
            var buf: [400]u8 = undefined;
            if (text.eqlFold(self.name(&buf), name_)) return;
        }
        return error.NoSuchZone;
    }
    pub fn name(self: *const WindowsZone, out: *[400]u8) []const u8 {
        const len = std.mem.findScalar(u16, &self.info.key, 0) orelse self.info.key.len;
        return out[0 .. std.unicode.utf16LeToUtf8(out, self.info.key[0..len]) catch 0];
    }
    pub fn zone(self: *const WindowsZone) Zone {
        return .{ .ctx = self, .offset = offsetAt };
    }
    fn offsetAt(ctx: *const anyopaque, utc: i64) i64 {
        const self: *const WindowsZone = @ptrCast(@alignCast(ctx));
        const d: Date = .from(@divFloor(utc, day_s));
        const s = @mod(utc, day_s);
        const from: SystemTime = .{ .year = @intCast(std.math.clamp(d.year, 1601, 30000)), .month = d.month, .day = d.day, .hour = @intCast(@divFloor(s, 3600)), .minute = @intCast(@mod(@divFloor(s, 60), 60)), .second = @intCast(@mod(s, 60)) };
        var to: SystemTime = .{};
        if (SystemTimeToTzSpecificLocalTimeEx(&self.info, &from, &to) == 0) return -@as(i64, self.info.bias) * 60;
        const day = (Date{ .year = to.year, .month = @intCast(to.month), .day = @intCast(to.day) }).days();
        return day * day_s + @as(i64, to.hour) * 3600 + @as(i64, to.minute) * 60 + to.second - utc;
    }
};

// ── Tests ───────────────────────────────────────────────────────────────────
const testing = std.testing;

fn clock(comptime s: []const u8) i64 {
    return text.parseIsoTime(s ++ ":00").?;
}
fn expectRuns(rule: Rule, zone: Zone, after: i64, comptime list: []const []const u8) !void {
    var at = after;
    inline for (list) |s| {
        at = rule.next(at, zone) orelse return error.TestUnexpectedResult;
        errdefer std.debug.print("wanted {s}, got {any} +{d}\n", .{ s, Date.from(@divFloor(zone.local(at), day_s)), @mod(zone.local(at), day_s) });
        try testing.expectEqual(clock(s), zone.local(at));
    }
}

test "schedule: dates" {
    var d: i64 = -1000;
    while (d < 60000) : (d += 7) try testing.expectEqual(d, Date.from(d).days());
    try testing.expect(!(Date{ .year = 2026, .month = 2, .day = 29 }).valid());
}

test "schedule: clock changes in New York" {
    var w: SystemZone = .{};
    try w.open(if (mac) "America/New_York" else "Eastern Standard Time");
    const z = w.zone();
    const from = z.moment(clock("2026-03-07T00:00"));
    // 02:30 does not exist on 8 March 2026.
    try expectRuns(.{ .time = 150, .start = .{ .year = 2026, .month = 3, .day = 1 } }, z, from, &.{ "2026-03-07T02:30", "2026-03-08T03:30", "2026-03-09T02:30" });
    // 01:30 happens twice on 1 November: once is enough.
    const daily: Rule = .{ .time = 90, .start = .{ .year = 2026, .month = 10, .day = 31 } };
    try expectRuns(daily, z, z.moment(clock("2026-10-31T12:00")), &.{ "2026-11-01T01:30", "2026-11-02T01:30" });
    const twice = daily.next(z.moment(clock("2026-10-31T12:00")), z).?;
    try testing.expectEqual(@as(i64, -4 * 3600), z.offset(z.ctx, twice));
    // Hourly across the gap: 02:00 and 03:00 are one moment.
    try expectRuns(.{ .kind = .hourly, .time = 0, .start = .{ .year = 2026, .month = 3, .day = 1 } }, z, z.moment(clock("2026-03-08T00:30")), &.{ "2026-03-08T01:00", "2026-03-08T03:00", "2026-03-08T04:00" });
    // A daily run keeps its wall time though the days are 23 and 25 hours.
    const nine: Rule = .{ .start = .{ .year = 2026, .month = 3, .day = 1 } };
    const a = nine.next(z.moment(clock("2026-03-07T10:00")), z).?;
    try testing.expectEqual(@as(i64, 23 * 3600), a - nine.next(a - 23 * 3600 - 1, z).?);
    try testing.expectError(error.NoSuchZone, w.open("Nowhere Standard Time"));
}

test "schedule: a zone that changes by half an hour, and one that never does" {
    var w: SystemZone = .{};
    try w.open(if (mac) "Australia/Lord_Howe" else "Lord Howe Standard Time");
    const z = w.zone();
    // On 4 October 2026 02:00 becomes 02:30.
    try expectRuns(.{ .time = 135, .start = .{ .year = 2026, .month = 10, .day = 1 } }, z, z.moment(clock("2026-10-03T12:00")), &.{ "2026-10-04T02:45", "2026-10-05T02:15" });
    try w.open("UTC");
    try testing.expectEqual(@as(i64, 0), w.zone().offset(&w, 1_800_000_000));
}

test "schedule: weeks and months" {
    var w: SystemZone = .{};
    try w.open("UTC");
    const z = w.zone();
    try expectRuns(.{ .kind = .monthly, .month_day = 31, .start = .{ .year = 2027, .month = 12, .day = 1 } }, z, clock("2027-12-01T00:00"), &.{ "2027-12-31T09:00", "2028-01-31T09:00", "2028-02-29T09:00", "2028-03-31T09:00", "2028-04-30T09:00" });
    try expectRuns(.{ .kind = .monthly, .month_day = 5, .every = 3, .start = .{ .year = 2026, .month = 1, .day = 10 } }, z, clock("2026-01-01T00:00"), &.{ "2026-04-05T09:00", "2026-07-05T09:00" });
    try expectRuns(.{ .days = weekdays, .start = .{ .year = 2026, .month = 12, .day = 25 } }, z, clock("2026-12-25T10:00"), &.{ "2026-12-28T09:00", "2026-12-29T09:00" });
    // Every second week, Monday and Friday, from Friday 25 December 2026.
    try expectRuns(.{ .kind = .weekly, .every = 2, .days = 0b0010001, .start = .{ .year = 2026, .month = 12, .day = 25 } }, z, clock("2026-12-01T00:00"), &.{ "2026-12-25T09:00", "2027-01-04T09:00", "2027-01-08T09:00", "2027-01-18T09:00" });
    try expectRuns(.{ .kind = .hourly, .every = 5, .time = 480, .until = 1080, .days = 1, .start = .{ .year = 2026, .month = 12, .day = 28 } }, z, clock("2026-12-01T00:00"), &.{ "2026-12-28T08:00", "2026-12-28T13:00", "2026-12-28T18:00", "2027-01-04T08:00" });
    const once: Rule = .{ .kind = .once, .start = .{ .year = 2026, .month = 12, .day = 28 } };
    try testing.expect(once.next(once.next(0, z).?, z) == null);
    const ends: Rule = .{ .start = .{ .year = 2026, .month = 12, .day = 1 }, .end = .{ .year = 2026, .month = 12, .day = 2 } };
    try testing.expect(ends.next(clock("2026-12-02T09:00"), z) == null);
    try expectRuns(.{ .kind = .monthly, .every = 99, .start = .{ .year = 2026, .month = 1, .day = 2 } }, z, clock("2026-01-03T00:00"), &.{"2034-04-01T09:00"});
    try testing.expect((Rule{ .kind = .weekly, .days = 0, .start = .{ .year = 2026, .month = 1, .day = 1 } }).problem() != null);
}

test "schedule: missed, late, twice, set back" {
    var w: SystemZone = .{};
    try w.open("UTC");
    const z = w.zone();
    var t: Task = .{ .id = 3, .rule = .{ .start = .{ .year = 2026, .month = 12, .day = 1 } } };
    t.plan(clock("2026-12-01T00:00"), z);
    try testing.expect(t.check(clock("2026-12-01T08:59"), z) == .nothing);
    const on_time = t.check(clock("2026-12-01T09:01"), z).run;
    try testing.expect(!on_time.late and on_time.missed == 0);
    try testing.expect(t.check(clock("2026-12-01T09:02"), z) == .nothing and !t.runNow());
    // A crash now: the run is not started again.
    var out: [600]u8 = undefined;
    var back = Task.decode(try t.encode("UTC", &out)).?;
    try testing.expect(back.recover() and back.last == .interrupted);
    try testing.expect(back.check(clock("2026-12-01T09:03"), z) == .nothing);
    t.finished(clock("2026-12-01T09:05"), .done);
    // Off for four days: one run, not four.
    const late = t.check(clock("2026-12-05T12:00"), z).run;
    try testing.expect(late.late and late.missed == 4);
    try testing.expectEqual(clock("2026-12-06T09:00"), t.next_at.?);
    // Still running when the next is due.
    try testing.expect(t.check(clock("2026-12-06T09:01"), z) == .busy);
    t.finished(clock("2026-12-06T09:02"), .done);
    t.missed = .skip;
    try testing.expectEqual(@as(u32, 2), t.check(clock("2026-12-07T12:00"), z).skipped);
    t.paused = true;
    try testing.expect(t.check(clock("2026-12-09T12:00"), z) == .nothing);
    t.paused = false;
    try testing.expect(t.check(clock("2026-12-09T12:01"), z) == .nothing);
    // The clock was years ahead and is put right.
    t.missed = .run_once;
    t.plan(clock("2030-01-01T00:00"), z);
    try testing.expect(t.check(clock("2026-12-10T08:00"), z) == .nothing);
    try testing.expectEqual(clock("2026-12-10T09:00"), t.next_at.?);
    try testing.expect(Task.decode("{\"id\":\"1\"}") == null);
}

test {
    if (mac) _ = @import("schedule_mac.sig");
}
