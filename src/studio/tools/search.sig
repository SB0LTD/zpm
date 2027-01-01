//! The search in files. One thread walks the folders (walk.sig) and up to
//! three others open and read the files; when they are behind, the walking
//! one takes a file too. Most of the time goes into opening files, where
//! Windows looks at each one, so that is what is done side by side.
//!
//! The files stand in a ring in the order of the walk, and what was found is
//! taken from it in that order. So the answer is the same with any number of
//! threads, also when it ends at the limit of results: nothing it says comes
//! from files behind the one it ended at. Only the time limit and a stop
//! depend on how far the computer came.
//!
//! The shape is made to cost few words: the name of a file once, then its
//! lines; equal lines of a file once with all their numbers; a long line cut
//! around the hit; and a file with the very same lines as one before, as in
//! a copy of a repository, only by its name.
//!
//!     src\a.sig
//!     12: const x = 1;
//!     30 41: return x;
//!     [The same lines in copy\src\a.sig]
const std = @import("std");
const builtin = @import("builtin");
const services = @import("studio_services");
const worker = @import("worker_thread");
const paths = @import("paths.sig");
const files = @import("files.sig");
const walk_ = @import("walk.sig");
const sys = services.sys;
const text = services.text;
const Files = files.Files;
const Error = files.Error;
const Out = files.Out;
const Regex = files.Regex;
const mac = builtin.os.tag == .macos;

extern "kernel32" fn ReadFile(paths.Handle, [*]u8, u32, *u32, ?*anyopaque) callconv(.winapi) c_int;
extern "kernel32" fn GetActiveProcessorCount(u16) callconv(.winapi) u32;
fn processors() usize {
    // _SC_NPROCESSORS_ONLN of the Mac's unistd.h
    if (mac) return @intCast(@max(1, std.c.sysconf(58)));
    return @max(1, GetActiveProcessorCount(0xffff));
}

pub const most_threads = 8;
/// Files on their way; a power of two.
const slots = 64;
const most_text = 4 << 20;
/// Lines kept of one file, and shown of it when there are others.
const most_rows = 200;
const most_among = 40;
/// Bytes shown of one line.
const widest = 200;
/// Steps of a regular expression in one line and in one file; a line takes
/// about a tenth of a second at most, so that a stop need not wait.
const line_work = 20_000_000;
const file_work = 400_000_000;

const End = enum(u8) {
    through,
    unreadable,
    too_big,
    not_utf8,
    /// The regular expression took too long; what was found counts.
    too_slow,
    /// The search was over before the file was.
    unfinished,
};
const Part = struct {
    rows: u32 = 0,
    /// Lines of the file those rows stand for.
    lines: u32 = 0,
    len: usize = 0,
};
const Found = struct {
    end: End,
    /// Lines with a hit.
    lines: u32,
    read: usize,
    /// All rows there are, and the first of them.
    whole: Part,
    short: Part,
    text: [14 << 10]u8,
};
const Job = struct {
    path: [sys.path_max]u8,
    len: usize,
    /// Where the walk was with this file.
    point: walk_.Point,
    found: Found,
    done: std.atomic.Value(bool),
};
const Kept = struct {
    path: []const u8,
    text: []const u8,
    /// Of all its rows, as is `len`.
    hash: u64,
    len: usize,
    lines: u32,
    shown: u32,
    same: [4][]const u8,
    same_named: usize,
    same_n: usize,
};

/// About 19 MB, of which only what is used is touched. Comes zeroed.
pub const Work = struct {
    walk: walk_.Walk,
    jobs: [slots]Job,
    hands: [most_threads]Hand,

    // What all threads read; set before they begin.
    root: paths.Handle,
    needle: []const u8,
    by_rule: bool,
    match_case: bool,
    around: usize,
    limits: files.SearchLimits,
    cancel: ?*const services.net_socket.Cancel,
    until: u64,

    /// Files are put in at `tail`, taken at `next` and used up at `head`.
    tail: std.atomic.Value(u32),
    next: std.atomic.Value(u32),
    head: u32,
    halt: std.atomic.Value(bool),
    more: worker.Signal,
    finished: worker.Signal,

    // Only the walking thread's.
    /// What of a job's path is above the start of the search.
    above: usize,
    why: ?walk_.Why,
    kept: [256]Kept,
    kept_n: usize,
    /// All rows of the first file with hits, for when it is the only one.
    whole: []const u8,
    whole_shown: u32,
    hits: usize,
    shown: usize,
    looked: usize,
    read: u64,
    unreadable: usize,
    big: usize,
    not_utf8: usize,
    slow: usize,
    last: [sys.path_max]u8,
    last_len: usize,
    point: walk_.Point,
    store: [64 << 10]u8,
    stored: usize,

    fn prepare(s: *Work, f: *Files, needle: []const u8, how: files.Search) void {
        s.root = s.walk.root;
        s.needle = needle;
        s.by_rule = how.regex != null;
        s.match_case = how.match_case;
        s.around = @min(how.around, files.max_around);
        s.limits = how.limits;
        s.limits.file_bytes = @min(how.limits.file_bytes, most_text);
        s.cancel = f.cancel;
        s.until = s.walk.until;
        s.tail.store(0, .monotonic);
        s.next.store(0, .monotonic);
        s.head = 0;
        s.halt.store(false, .monotonic);
        s.above = s.walk.base - s.walk.share;
        s.why = null;
        s.kept_n = 0;
        s.whole = "";
        s.whole_shown = 0;
        s.hits = 0;
        s.shown = 0;
        s.looked = 0;
        s.read = 0;
        s.unreadable = 0;
        s.big = 0;
        s.not_utf8 = 0;
        s.slow = 0;
        s.last_len = 0;
        s.point = .{};
        s.stored = 0;
        for (&s.hands) |*h| {
            h.work = s;
            if (how.regex) |r| h.regex = r.*;
        }
    }

    /// Asked for by every thread, in between.
    fn over(s: *const Work) bool {
        if (s.halt.load(.acquire)) return true;
        if (s.cancel) |c| if (c.requested()) return true;
        return sys.monotonicMs() > s.until;
    }

    fn go(s: *Work, pattern: []const u8) Error!void {
        const walk = &s.walk;
        while (try walk.next()) |e| {
            if (pattern.len > 0) {
                if (!files.like(e.name, pattern)) continue;
            } else if (isBinary(e.name)) continue;
            if (e.size > s.limits.file_bytes) {
                walk.counts.big += 1;
                continue;
            }
            if (!walk.counted()) break;
            if (!s.settle(false)) return;
            const at = s.tail.load(.monotonic);
            const job = &s.jobs[at % slots];
            const path = walk.belowRoot();
            @memcpy(job.path[0..path.len], path);
            job.len = path.len;
            job.point = walk.point();
            job.done.store(false, .monotonic);
            s.tail.store(at +% 1, .release);
            s.more.notify();
        }
        if (walk.why == null or walk.why.? == .files) _ = s.settle(true);
    }

    /// Go on until there is room for one more file, or (`all`) until every
    /// file was looked at. False when the search is over.
    fn settle(s: *Work, all: bool) bool {
        while (true) {
            const seen = s.finished.epoch.load(.acquire);
            if (!s.collect()) return false;
            const open = s.tail.load(.monotonic) -% s.head;
            if (open == 0 or (!all and open < slots)) return true;
            if (s.cancel) |c| if (c.requested()) {
                s.why = .stopped;
                return false;
            };
            if (sys.monotonicMs() > s.until) {
                s.why = .time;
                return false;
            }
            if (!s.hands[0].one()) s.finished.wait(seen, 20);
        }
    }
    /// Take in the files that are done, in their order. False when no more
    /// are wanted.
    fn collect(s: *Work) bool {
        while (s.head != s.tail.load(.monotonic)) {
            const job = &s.jobs[s.head % slots];
            if (!job.done.load(.acquire)) return true;
            if (job.found.end == .unfinished) {
                if (s.why == null) s.why = if (s.cancel != null and s.cancel.?.requested()) .stopped else .time;
                return false;
            }
            if (!s.keep(job)) {
                s.why = .results;
                return false;
            }
            s.head +%= 1;
        }
        return true;
    }

    /// False when there is no room for it: then it was not looked at.
    fn keep(s: *Work, job: *const Job) bool {
        const r = &job.found;
        const name = job.path[@min(s.above, job.len)..job.len];
        const counts = r.end == .through or r.end == .too_slow;
        if (counts and r.lines > 0 and !s.add(r, name)) return false;
        switch (r.end) {
            .through, .unfinished => {},
            .unreadable => s.unreadable += 1,
            .too_big => s.big += 1,
            .not_utf8 => s.not_utf8 += 1,
            .too_slow => s.slow += 1,
        }
        s.looked += 1;
        s.read += r.read;
        s.point = job.point;
        @memcpy(s.last[0..name.len], name);
        s.last_len = name.len;
        return true;
    }
    fn add(s: *Work, r: *const Found, name: []const u8) bool {
        const whole = r.text[0..r.whole.len];
        const short = r.text[0..r.short.len];
        const hash = std.hash.Wyhash.hash(r.lines, whole);
        for (s.kept[0..s.kept_n]) |*k| {
            if (k.hash != hash or k.len != whole.len or k.lines != r.lines or !std.mem.eql(u8, k.text, short)) continue;
            if (!text.eqlFold(sys.baseName(k.path), sys.baseName(name))) continue;
            if (k.same_named < k.same.len and s.shown + name.len <= s.limits.bytes) if (s.stow(name)) |n| {
                k.same[k.same_named] = n;
                k.same_named += 1;
                s.shown += name.len + 2;
            };
            k.same_n += 1;
            return true;
        }
        if (s.kept_n == s.kept.len or s.hits >= s.limits.hits) return false;
        if (s.kept_n > 0 and s.shown + name.len + short.len > s.limits.bytes) return false;
        const first = s.kept_n == 0;
        const path = s.stow(name) orelse return false;
        const rows = s.stow(if (first) whole else short) orelse return false;
        if (first) {
            s.whole = rows;
            s.whole_shown = r.whole.lines;
        }
        s.kept[s.kept_n] = .{
            .path = path,
            .text = rows[0..short.len],
            .hash = hash,
            .len = whole.len,
            .lines = r.lines,
            .shown = r.short.lines,
            .same = @splat(""),
            .same_named = 0,
            .same_n = 0,
        };
        s.kept_n += 1;
        s.hits += r.short.rows;
        s.shown += name.len + short.len + 2;
        return true;
    }
    fn stow(s: *Work, bytes: []const u8) ?[]const u8 {
        if (bytes.len > s.store.len - s.stored) return null;
        const to = s.store[s.stored..][0..bytes.len];
        @memcpy(to, bytes);
        s.stored += bytes.len;
        return to;
    }

    /// `why` first: the end of a long result may be cut off.
    fn answer(s: *Work, w: *Out, chat: u64, path: []const u8, why: ?walk_.Why) void {
        if (why) |x| s.walk.unfinished(w, chat, path, x, s.looked, s.last[0..s.last_len], s.point);
        if (s.kept_n == 0) w.put(if (why == null) "[Nothing found]\n" else "[Nothing found in those]\n");
        for (s.kept[0..s.kept_n], 0..) |*k, i| {
            if (i > 0) w.put("\n");
            const only = s.kept_n == 1;
            w.put(k.path);
            w.put("\n");
            w.put(if (only) s.whole else k.text);
            const shown = if (only) s.whole_shown else k.shown;
            if (k.lines > shown) w.print("[{d} more lines with a hit in this file]\n", .{k.lines - shown});
            if (k.same_n > 0) {
                w.put("[The same lines in ");
                for (k.same[0..k.same_named], 0..) |name, j| {
                    if (j > 0) w.put(", ");
                    w.put(name);
                }
                const rest = k.same_n - k.same_named;
                if (rest > 0) w.print("{s}{d} {s}", .{ if (k.same_named > 0) " and " else "", rest, if (k.same_named > 0) "more" else "other files with this name" });
                w.put("]\n");
            }
        }
        s.walk.copies(w, s.point.notes);
        if (s.not_utf8 > 0) w.print("[{d} files with a hit are not UTF-8 text and are not shown]\n", .{s.not_utf8});
        if (s.slow > 0) w.print("[{d} files were not searched to their end: the regular expression takes too long in them]\n", .{s.slow});
        var counts = s.point.counts;
        counts.skipped += s.unreadable;
        counts.big += s.big;
        s.walk.report(w, counts);
    }
};

/// Look for a text, or a rule, in the files below a folder.
pub fn run(f: *Files, chat: u64, path: []const u8, needle: []const u8, pattern: []const u8, how: files.Search) Error![]const u8 {
    if (needle.len == 0) return error.BadArguments;
    const began = sys.monotonicMs();
    const s = f.work.get();
    try s.walk.start(f, chat, path, how.all, how.limits);
    s.prepare(f, needle, how);
    const wanted: usize = if (how.threads > 0) how.threads else processors();
    // The first of the hands is this thread. With fewer it only takes longer.
    var threads: usize = 1;
    while (threads < @min(wanted, most_threads)) : (threads += 1) s.hands[threads].thread.start(serve, &s.hands[threads]) catch break;
    const went = s.go(pattern);
    s.halt.store(true, .release);
    s.more.notify();
    for (&s.hands) |*h| h.thread.join() catch {};
    s.walk.end();
    try went;
    // What was done when the time was over counts, too.
    if (s.why == null or s.why.? != .results) _ = s.collect();
    const why = s.why orelse s.walk.why;
    // At the end the walk knows more than its last file did.
    if (why == null) s.point = s.walk.point();
    f.searched = .{ .files = s.looked, .bytes = s.read, .ms = sys.monotonicMs() - began, .threads = threads, .complete = why == null };
    var w: Out = .{ .buf = &f.out };
    s.answer(&w, chat, path, why);
    return w.done();
}

fn serve(raw: ?*anyopaque) void {
    const hand: *Hand = @ptrCast(@alignCast(raw.?));
    const s = hand.work;
    while (!s.halt.load(.acquire)) {
        const seen = s.more.epoch.load(.acquire);
        if (!hand.one()) s.more.wait(seen, 50);
    }
}

const Row = struct {
    /// The line in the file, without the blanks around it.
    from: u32,
    to: u32,
    /// Where in it the hit is.
    at: u32,
    n: u32,
    numbers: [6]u32,
};

/// What one thread works with.
const Hand = struct {
    work: *Work,
    thread: worker.Thread,
    regex: Regex,
    rows: [most_rows]Row,
    /// Work since `over` was asked.
    since: u64,
    body: [most_text + 1]u8,

    /// Look at the next file nobody has taken; false when there is none.
    fn one(h: *Hand) bool {
        const s = h.work;
        while (true) {
            const at = s.next.load(.acquire);
            if (at == s.tail.load(.acquire)) return false;
            if (s.next.cmpxchgStrong(at, at +% 1, .acq_rel, .acquire) != null) continue;
            const job = &s.jobs[at % slots];
            h.look(job);
            job.done.store(true, .release);
            s.finished.notify();
            return true;
        }
    }

    fn look(h: *Hand, job: *Job) void {
        const s = h.work;
        const r = &job.found;
        r.end = .through;
        r.lines = 0;
        r.read = 0;
        r.whole = .{};
        r.short = .{};
        h.since = 0;
        if (s.over()) {
            r.end = .unfinished;
            return;
        }
        const file = paths.openBelow(s.root, job.path[0..job.len], .file, .existing) catch {
            r.end = .unreadable;
            return;
        };
        defer paths.close(file);
        const body = h.load(file) catch |err| {
            r.end = switch (err) {
                error.TooBig => .too_big,
                error.IoFailed => .unreadable,
                error.Over => .unfinished,
                // Not text at all: nothing to say about it.
                error.Binary => .through,
            };
            return;
        };
        r.read = body.len;
        h.hits(body, r) catch |err| {
            r.end = switch (err) {
                error.Over => .unfinished,
                error.NotUtf8 => .not_utf8,
                error.TooMuch => .too_slow,
            };
        };
    }

    /// The file, when it has no zero byte near its start.
    fn load(h: *Hand, file: paths.Handle) error{ TooBig, IoFailed, Over, Binary }![]const u8 {
        var at: usize = 0;
        while (true) {
            const most: usize = if (at == 0) 64 << 10 else 1 << 20;
            const ask: u32 = @intCast(@min(h.body.len - at, most));
            var n: u32 = 0;
            if (mac) {
                n = @intCast(paths.read(file, h.body[at..][0..ask]) catch return error.IoFailed);
            } else if (ReadFile(file, h.body[at..].ptr, ask, &n, null) == 0) return error.IoFailed;
            if (at == 0 and std.mem.findScalar(u8, h.body[0..@min(n, 8192)], 0) != null) return error.Binary;
            at += n;
            if (at > h.work.limits.file_bytes) return error.TooBig;
            // Less than was asked for: that was the end.
            if (n < ask) return h.body[0..at];
            if (h.work.over()) return error.Over;
        }
    }

    const Trouble = error{ Over, NotUtf8, TooMuch };
    fn hits(h: *Hand, body: []const u8, r: *Found) Trouble!void {
        const s = h.work;
        var out: Out = .{ .buf = &r.text };
        const most: u32 = @intCast(@min(most_rows, s.limits.hits));
        const short: u32 = @min(most, most_among);
        var near: Near = .{ .out = &out, .body = body, .around = s.around };
        var rows: usize = 0;
        var left: u64 = file_work;
        var at: usize = 0;
        var line: u32 = 1;
        var trouble: ?Trouble = null;
        while (true) {
            const found = (if (s.by_rule) h.nextLine(body, at, &left) catch |err| {
                if (err == error.Over) return err;
                trouble = err;
                break;
            } else find(body, at, s.needle, s.match_case)) orelse break;
            // Looked at only now: most files have no hit.
            if (r.lines == 0 and !std.unicode.utf8ValidateSlice(body)) return error.NotUtf8;
            line += @intCast(std.mem.countScalar(u8, body[at..found], '\n'));
            const start = if (std.mem.findScalarLast(u8, body[0..found], '\n')) |p| p + 1 else 0;
            const end = std.mem.findScalarPos(u8, body, found, '\n') orelse body.len;
            r.lines += 1;
            if (s.around > 0) {
                if (r.whole.rows < most and r.whole.rows + 1 == r.lines) {
                    const mark = out.len;
                    near.before(line);
                    near.show(line, start, end, ':', h.place(body[start..end], found - start));
                    near.until = line + s.around;
                    if (out.over) out.len = mark else {
                        r.whole = .{ .rows = r.lines, .lines = r.lines, .len = out.len };
                        if (r.lines <= short) r.short = r.whole;
                    }
                }
            } else rows = h.note(rows, most, body, start, end, found, line);
            if (end == body.len) break;
            at = end + 1;
            line += 1;
            h.since += end - start + 100;
            if (h.since > 1 << 20) try h.breathe();
        }
        if (s.around > 0) {
            // The lines after the last hit, when all hits are shown.
            if (!out.over and r.whole.rows == r.lines) {
                const mark = out.len;
                near.after();
                if (!out.over) {
                    const all = r.short.len == mark;
                    r.whole.len = out.len;
                    if (all) r.short.len = out.len;
                }
            }
        } else for (h.rows[0..rows]) |*row| {
            for (row.numbers[0..@min(row.n, row.numbers.len)], 0..) |n, i| out.print("{s}{d}", .{ if (i == 0) "" else " ", n });
            if (row.n > row.numbers.len) out.print(" and {d} more", .{row.n - row.numbers.len});
            out.put(": ");
            const words = body[row.from..row.to];
            cut(&out, words, h.place(words, row.at));
            out.put("\n");
            if (out.over) break;
            r.whole = .{ .rows = r.whole.rows + 1, .lines = r.whole.lines + row.n, .len = out.len };
            if (r.whole.rows <= short) r.short = r.whole;
        }
        if (trouble) |err| return err;
    }

    /// Note a line with a hit, or its number with the line that is the same.
    fn note(h: *Hand, rows: usize, most: usize, body: []const u8, start: usize, end: usize, found: usize, line: u32) usize {
        const left = std.mem.trimStart(u8, body[start..end], " \t\r");
        const from = end - left.len;
        const words = std.mem.trimEnd(u8, left, " \t\r");
        for (h.rows[0..rows]) |*row| {
            if (row.to - row.from != words.len or !std.mem.eql(u8, body[row.from..row.to], words)) continue;
            if (row.n < row.numbers.len) row.numbers[row.n] = line;
            row.n += 1;
            return rows;
        }
        if (rows == most) return rows;
        h.rows[rows] = .{ .from = @intCast(from), .to = @intCast(from + words.len), .at = @intCast(found -| from), .n = 1, .numbers = @splat(line) };
        return rows + 1;
    }

    fn breathe(h: *Hand) error{Over}!void {
        h.since = 0;
        if (h.work.over()) return error.Over;
    }

    /// The start of the next line the rule fits.
    fn nextLine(h: *Hand, body: []const u8, from: usize, left: *u64) error{ Over, TooMuch }!?usize {
        var at = from;
        while (at < body.len) {
            const to = std.mem.findScalarPos(u8, body, at, '\n') orelse body.len;
            const most = @min(left.*, line_work);
            var budget: u64 = most;
            const fits = try h.regex.matches(std.mem.trimEnd(u8, body[at..to], "\r"), &budget);
            left.* -= most - budget;
            if (fits) return at;
            h.since += most - budget + (to - at) + 1;
            if (h.since > 2 << 20) try h.breathe();
            at = to + 1;
        }
        return null;
    }
    /// Where the hit is in a line that may have to be cut. A rule only says
    /// that a line fits, so the last place it still fits from is looked for.
    fn place(h: *Hand, line: []const u8, known: usize) usize {
        if (!h.work.by_rule or line.len <= widest) return known;
        var low: usize = 0;
        var high = line.len;
        var budget: u64 = line_work;
        while (high - low > 8) {
            const middle = low + (high - low) / 2;
            const fits = h.regex.matches(line[middle..], &budget) catch break;
            if (fits) low = middle else high = middle;
        }
        return low;
    }
};

/// The lines around the hits of one file. No line is shown twice, and `--`
/// stands where some were passed over.
const Near = struct {
    out: *Out,
    body: []const u8,
    around: usize,
    first: bool = true,
    /// The next line that was not shown.
    at: usize = 0,
    line: usize = 1,
    /// The last line to show after the hit before.
    until: usize = 0,

    fn show(self: *Near, line: usize, from: usize, to: usize, mark: u8, hit: usize) void {
        self.out.print("{d}{c} ", .{ line, mark });
        // With lines around it, how far in a line begins says something.
        cut(self.out, std.mem.trimEnd(u8, self.body[from..to], " \t\r"), hit);
        self.out.put("\n");
        self.at = @min(to + 1, self.body.len);
        self.line = line + 1;
    }
    fn step(self: *Near, visible: bool) bool {
        if (self.at >= self.body.len) return false;
        const to = std.mem.findScalarPos(u8, self.body, self.at, '\n') orelse self.body.len;
        if (visible) self.show(self.line, self.at, to, '-', 0) else {
            self.at = @min(to + 1, self.body.len);
            self.line += 1;
        }
        return true;
    }
    fn after(self: *Near) void {
        while (self.line <= self.until and self.step(true)) {}
    }
    /// Up to the hit in `line`.
    fn before(self: *Near, line: usize) void {
        while (self.line <= self.until and self.line < line and self.step(true)) {}
        const from = line -| self.around;
        const gap = self.line < from;
        while (self.line < from and self.step(false)) {}
        if (gap and !self.first) self.out.put("--\n");
        self.first = false;
        while (self.line < line and self.step(true)) {}
    }
};

/// A line, or the part of a long one around `at`.
fn cut(w: *Out, line: []const u8, at: usize) void {
    if (line.len <= widest) return w.put(line);
    // Some of what is before the hit, and more of what is behind it.
    var from = @min(at -| widest / 4, line.len - widest);
    while (from < line.len and line[from] & 0xC0 == 0x80) from += 1;
    const part = text.utf8Prefix(line[from..], widest);
    if (from > 0) w.put("\u{2026}");
    w.put(part);
    if (from + part.len < line.len) w.put("\u{2026}");
}

const Block = @Vector(32, u8);
fn equal(block: Block, c: u8) u32 {
    return @bitCast(block == @as(Block, @splat(c)));
}
/// Where `needle` is from `from` on; without `match_case` a letter of ASCII
/// fits in either case. Looks at 32 places at once, by the first and the
/// last letter.
fn find(body: []const u8, from: usize, needle: []const u8, match_case: bool) ?usize {
    if (needle.len == 0 or from > body.len or needle.len > body.len - from) return null;
    const last = needle.len - 1;
    const a = [2]u8{ needle[0], needle[last] };
    const low = if (match_case) a else [2]u8{ std.ascii.toLower(a[0]), std.ascii.toLower(a[1]) };
    const high = if (match_case) a else [2]u8{ std.ascii.toUpper(a[0]), std.ascii.toUpper(a[1]) };
    const end = body.len - last;
    var i = from;
    while (i + 32 <= end) : (i += 32) {
        const first: Block = body[i..][0..32].*;
        const final: Block = body[i + last ..][0..32].*;
        var mask = (equal(first, low[0]) | equal(first, high[0])) & (equal(final, low[1]) | equal(final, high[1]));
        while (mask != 0) : (mask &= mask - 1) {
            const at = i + @ctz(mask);
            if (same(body[at..][0..needle.len], needle, match_case)) return at;
        }
    }
    while (i < end) : (i += 1) if (same(body[i..][0..needle.len], needle, match_case)) return i;
    return null;
}
fn same(a: []const u8, b: []const u8, match_case: bool) bool {
    return if (match_case) std.mem.eql(u8, a, b) else std.ascii.eqlIgnoreCase(a, b);
}

/// Files that are never text, by their names: opening one costs more than
/// reading it. Not asked when the search names files itself.
const binary = [_][]const u8{
    ".png", ".jpg", ".jpeg", ".gif",  ".webp", ".ico",  ".exe",  ".dll",  ".pdb",         ".lib",  ".zip",  ".gz",  ".7z",  ".xz",    ".zst",
    ".jar", ".mp3", ".mp4",  ".webm", ".ogg",  ".flac", ".wasm", ".gguf", ".safetensors", ".onnx", ".woff", ".ttf", ".otf", ".woff2", ".pyc",
};
fn isBinary(name: []const u8) bool {
    for (binary) |b| if (std.ascii.endsWithIgnoreCase(name, b)) return true;
    return false;
}

// ── Tests ───────────────────────────────────────────────────────────────────
const testing = std.testing;

test "search: a text is found at every place, in either case" {
    var body: [200]u8 = undefined;
    for (0..body.len - 5) |at| {
        @memset(&body, '.');
        @memcpy(body[at..][0..5], "NeedL");
        try testing.expectEqual(@as(?usize, at), find(&body, 0, "needl", false));
        try testing.expectEqual(@as(?usize, at), find(&body, at, "NeedL", true));
        try testing.expectEqual(@as(?usize, null), find(&body, 0, "needl", true));
        try testing.expectEqual(@as(?usize, null), find(&body, at + 1, "needl", false));
    }
    try testing.expectEqual(@as(?usize, 1), find("aab", 0, "ab", true));
    try testing.expectEqual(@as(?usize, 2), find("abc", 0, "C", false));
    try testing.expectEqual(@as(?usize, null), find("abc", 3, "c", false));
    try testing.expectEqual(@as(?usize, null), find("ab", 0, "abc", false));
}

test "search: a long line is cut around the hit" {
    var buf: [1000]u8 = undefined;
    var w: Out = .{ .buf = &buf };
    cut(&w, "short", 2);
    try testing.expectEqualStrings("short", try w.done());
    const line = "x" ** 300 ++ "HIT" ++ "y" ** 300;
    w.len = 0;
    cut(&w, line, 300);
    const got = try w.done();
    try testing.expect(std.mem.startsWith(u8, got, "\u{2026}x") and std.mem.endsWith(u8, got, "y\u{2026}"));
    try testing.expect(std.mem.find(u8, got, "HIT") != null and got.len == widest + 6);
    // A letter is not cut in two, and a hit past the end is no trouble.
    w.len = 0;
    cut(&w, "\u{5d0}" ** 200, 151);
    try testing.expect(std.unicode.utf8ValidateSlice(try w.done()));
    w.len = 0;
    cut(&w, line, 5000);
    try testing.expect(std.mem.endsWith(u8, try w.done(), "yyy"));
}
