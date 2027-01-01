//! Download queue: jobs of one or more files, run by a few worker threads.
//!
//! What a restart, a crash or a dishonest server cannot do:
//! - A file gets its real name only after its size and hash were checked;
//!   until then it is "<name>.part".
//! - "<name>.part.idx" lists a checksum for every piece written. On resume
//!   each piece is read back and checked; what fails is cut off, what passes
//!   is never fetched again. An index that belongs to other contents (size or
//!   hash differ) is not used.
//! - A resumed request must be answered from exactly the offset asked for. A
//!   server that ignores the range sends from the start, and the part we
//!   hold is skipped, not written twice.
//! - A hash that does not match discards the file; after one more try the
//!   job fails.
//! - Names come from the network: `safePath` admits only plain relative
//!   paths, and folders that are links are refused.
//!
//! Tokens are asked for when a request is made and never stored here.
const std = @import("std");
const worker = @import("worker_thread");
const db_file = @import("db_file");
const sys = @import("sys.sig");
const text = @import("text.sig");
const net = @import("net_socket.sig");
const http = @import("http_stream.sig");
const http_types = @import("zpm_http");
const hashing = @import("hashing.sig");
const hub = @import("hub.sig");
const secrets = @import("secrets.sig");
const xet = @import("xet.sig");

pub const Digest = hub.Digest;
pub const max_path = 240;
const chunk = 1024 * 1024;

pub const Config = struct {
    jobs: usize = 64,
    /// Over all jobs together.
    files: usize = 2048,
    workers: usize = 3,
};

/// Why a job stopped. The first group can be tried again as it is.
/// Stored in files: never renumber.
pub const Failure = enum(u8) {
    none = 0,
    offline = 1,
    timed_out = 2,
    server_error = 3,
    rate_limited = 4,
    bad_answer = 5,
    disk_full = 6,
    disk_error = 7,
    needs_token = 10,
    forbidden = 11,
    not_found = 12,
    /// The server's file is not the one described when the job was made.
    file_changed = 13,
    /// The contents did not match their checksum, twice.
    checksum = 14,
    /// Another file already has this name.
    file_exists = 15,
    unsafe_path = 16,
    _,

    pub fn message(self: Failure) []const u8 {
        return switch (self) {
            .none => "",
            .offline => "The server could not be reached.",
            .timed_out => "The server stopped answering.",
            .server_error => "The server reported an error.",
            .rate_limited => "The server asks to slow down. Try again later.",
            .bad_answer => "The server's answer made no sense.",
            .disk_full => "There is not enough free space.",
            .disk_error => "The file could not be written.",
            .needs_token => "The server wants a valid access token.",
            .forbidden => "The server refuses access to this file.",
            .not_found => "The file is not on the server.",
            .file_changed => "The file on the server has changed.",
            .checksum => "The downloaded file is damaged.",
            .file_exists => "A different file with this name exists.",
            .unsafe_path => "The file name is not allowed.",
            _ => "The download failed.",
        };
    }
};

pub const State = enum { queued, running, checking, retrying, pausing, paused, cancelling, cancelled, failed, done };

pub const FileSpec = struct {
    /// Below both the job's address and its folder, with "/".
    path: []const u8,
    size: u64,
    digest: Digest = .none,
};

pub const JobSpec = struct {
    /// Everything before the file path, ending in "/", already encoded.
    url_prefix: []const u8,
    folder: []const u8,
    /// Shown to the user.
    label: []const u8 = "",
    /// Free for the caller, such as the repo and quantization.
    tag: []const u8 = "",
    /// Send the token.
    authorize: bool = false,
    /// Replace files that exist with other contents. The old ones stay in
    /// place until the new ones are complete and checked.
    replace: bool = false,
    /// With one file: its path on the server, when it gets another name here.
    from: []const u8 = "",
    files: []const FileSpec,
};

pub const Space = struct { needed: u64 = 0, free: u64 = 0 };

pub const Error = error{
    Full,
    NoFiles,
    UnsafePath,
    DuplicateFile,
    /// The same files are already queued for this folder.
    AlreadyQueued,
    NotEnoughSpace,
    TooLong,
    InvalidUrl,
    NotFound,
    /// Not in this state (removing a running job, for one).
    WrongState,
    StoreFailed,
    ThreadFailed,
    DiskFailed,
};

pub const Snapshot = struct {
    id: u64 = 0,
    state: State = .queued,
    failure: Failure = .none,
    label_buf: [200]u8 = undefined,
    label_len: u16 = 0,
    tag_buf: [512]u8 = undefined,
    tag_len: u16 = 0,
    files: u32 = 0,
    files_done: u32 = 0,
    bytes: u64 = 0,
    bytes_done: u64 = 0,
    /// 0 when nothing has arrived for a few seconds.
    speed: u64 = 0,
    /// Null until the speed has settled.
    seconds_left: ?u64 = null,
    /// 100 only when every file is complete and checked.
    percent: u8 = 0,
    /// Files without a published hash could be checked for size only.
    size_only: bool = false,
    /// The way its first bytes were asked for; it goes on like that.
    method: ?Method = null,
    created_ms: i64 = 0,

    pub fn label(self: *const Snapshot) []const u8 {
        return self.label_buf[0..self.label_len];
    }
    pub fn tag(self: *const Snapshot) []const u8 {
        return self.tag_buf[0..self.tag_len];
    }
};

/// How files of the hub are fetched. `automatic`: as pieces where the hub
/// offers it, and plainly when that does not work.
pub const Method = enum(u8) { https, xet, automatic };

pub const Options = struct {
    method: Method = .https,
    /// Bytes per second over all downloads; 0 = no limit.
    speed_limit: u64 = 0,
    /// Space that must remain free.
    reserve: u64 = 512 * 1024 * 1024,
    /// Attempts in a row without a single new byte before a job fails.
    attempts: u32 = 8,
    backoff_ms: u32 = 1000,
    backoff_max_ms: u32 = 60_000,
    idle_ms: u32 = 30_000,
    /// False leaves unfinished jobs paused after a restart.
    resume_on_open: bool = true,
    token_ctx: ?*anyopaque = null,
    /// Fill in the token; false when there is none.
    token_fn: ?*const fn (ctx: ?*anyopaque, out: *secrets.Secret) bool = null,
    roots_fn: @FieldType(http.Options, "roots_fn") = null,
};

/// A relative path that stays inside its folder on every system whatever a server
/// calls its files.
pub fn safePath(path: []const u8) bool {
    if (path.len == 0 or path.len > max_path or !std.unicode.utf8ValidateSlice(path)) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        // Empty also covers a leading, trailing or double slash; a trailing
        // dot covers "." and "..".
        if (part.len == 0) return false;
        if (part[part.len - 1] == '.' or part[part.len - 1] == ' ' or part[0] == ' ') return false;
        for (part) |c| if (c < ' ' or c == 0x7f or std.mem.findScalar(u8, "\\:*?\"<>|", c) != null) return false;
        const stem = std.mem.trimEnd(u8, part[0 .. std.mem.findScalar(u8, part, '.') orelse part.len], " ");
        for ([_][]const u8{ "con", "prn", "aux", "nul", "conin$", "conout$" }) |device| if (text.eqlFold(stem, device)) return false;
        if (stem.len >= 4 and (text.eqlFold(stem[0..3], "com") or text.eqlFold(stem[0..3], "lpt"))) {
            const digit = stem[3..];
            for ([_][]const u8{ "0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "\u{b9}", "\u{b2}", "\u{b3}" }) |d| if (std.mem.eql(u8, digit, d)) return false;
        }
        // Our own working names.
        for ([_][]const u8{ ".part", ".part.idx" }) |ending| {
            if (part.len >= ending.len and text.eqlFold(part[part.len - ending.len ..], ending)) return false;
        }
    }
    return true;
}

// ── The index of a partial file ─────────────────────────────────────────────

const index_magic = "SBPART1\n";
const index_head = 96;
const index_entry = 16;

fn indexHeader(size: u64, digest: Digest, etag: u64) [index_head]u8 {
    var h: [index_head]u8 = @splat(0);
    h[0..8].* = index_magic.*;
    std.mem.writeInt(u64, h[8..16], size, .little);
    switch (digest) {
        // Without a hash the server's version mark ties the parts together.
        .none => std.mem.writeInt(u64, h[24..32], etag, .little),
        .sha256 => |d| {
            h[16] = 1;
            h[24..56].* = d;
        },
        .git_sha1 => |d| {
            h[16] = 2;
            h[24..44].* = d;
        },
    }
    std.mem.writeInt(u32, h[92..96], std.hash.Crc32.hash(h[0..92]), .little);
    return h;
}

fn indexEntry(at: u64, bytes: []const u8) [index_entry]u8 {
    var e: [index_entry]u8 = undefined;
    std.mem.writeInt(u32, e[0..4], @intCast(bytes.len), .little);
    std.mem.writeInt(u64, e[4..12], std.hash.XxHash64.hash(at, bytes), .little);
    std.mem.writeInt(u32, e[12..16], std.hash.Crc32.hash(e[0..12]), .little);
    return e;
}

fn partPath(target: []const u8, out: []u8) ?[]const u8 {
    return sys.suffixed(out, target, ".part") catch null;
}
fn indexPath(target: []const u8, out: []u8) ?[]const u8 {
    return sys.suffixed(out, target, ".part.idx") catch null;
}

/// `StoreT` is a store.Store(...). A few MB: static or caller-owned storage.
pub fn Manager(comptime config: Config, comptime StoreT: type) type {
    return struct {
        const Self = @This();
        const Want = enum(u8) { run = 0, pause = 1, cancel = 2 };

        const Job = struct {
            used: bool = false,
            id: u64 = 0,
            order: u64 = 0,
            want: Want = .run,
            /// With .cancel: drop the partial files too.
            discard: bool = false,
            /// Every file is complete.
            done: bool = false,
            authorize: bool = false,
            replace: bool = false,
            failure: Failure = .none,
            method: ?Method = null,
            created_ms: i64 = 0,
            url_buf: [1024]u8 = undefined,
            url_len: u16 = 0,
            folder_buf: [512]u8 = undefined,
            folder_len: u16 = 0,
            label_buf: [200]u8 = undefined,
            label_len: u16 = 0,
            tag_buf: [512]u8 = undefined,
            tag_len: u16 = 0,
            from_buf: [max_path]u8 = undefined,
            from_len: u16 = 0,
            space_checked: bool = false,
            // Speed.
            received: u64 = 0,
            sample_bytes: u64 = 0,
            sample_ms: u64 = 0,
            running_since: u64 = 0,
            speed: u64 = 0,

            fn url(self: *const Job) []const u8 {
                return self.url_buf[0..self.url_len];
            }
            fn folder(self: *const Job) []const u8 {
                return self.folder_buf[0..self.folder_len];
            }
        };

        const File = struct {
            used: bool = false,
            job: u16 = 0,
            /// Position in its job.
            index: u32 = 0,
            state: enum { waiting, checking, running, done } = .waiting,
            size: u64 = 0,
            digest: Digest = .none,
            /// Bytes on disk or on their way there.
            held: u64 = 0,
            attempts: u32 = 0,
            checksum_failures: u8 = 0,
            not_before: u64 = 0,
            path_buf: [max_path]u8 = undefined,
            path_len: u16 = 0,

            fn path(self: *const File) []const u8 {
                return self.path_buf[0..self.path_len];
            }
        };

        const Lane = struct {
            manager: *Self = undefined,
            thread: worker.Thread = .{},
            started: bool = false,
            cancel: net.Cancel = .{},
            file: ?usize = null,
            exchange: http.Exchange = .{},
            by_pieces: xet.Fetch = .{},
            part: db_file.File = .{},
            index: db_file.File = .{},
            hasher: hashing.Hasher = undefined,
            buf: [chunk]u8 = undefined,
            buf_len: usize = 0,
            flushed_ms: u64 = 0,
            /// Bytes safely in the partial file.
            stored: u64 = 0,
            /// Bytes of the answer to pass over because we have them.
            skip: u64 = 0,
            progressed: bool = false,
            etag: u64 = 0,
            known_etag: ?u64 = null,
            wait_ms: u64 = 0,
            fault: Failure = .none,
            /// Start this file from nothing on the next attempt.
            restart: bool = false,
            secret: secrets.Secret = .{},
            url: [http.url_max]u8 = undefined,
            target_buf: [sys.path_max]u8 = undefined,
        };

        mutex: worker.Mutex = .{},
        wake: worker.Signal = .{},
        options: Options = .{},
        store: *StoreT = undefined,
        opened: bool = false,
        stopping: bool = false,
        next_order: u64 = 1,
        jobs: [config.jobs]Job = @splat(.{}),
        files: [config.files]File = @splat(.{}),
        lanes: [config.workers]Lane = @splat(.{}),
        record: [config.files * (max_path + 64) + 4096]u8 = undefined,
        /// Virtual time up to which the speed limit is used up.
        paid_until: u64 = 0,
        /// Stored jobs that could not be read back.
        lost_jobs: u32 = 0,

        // ── Life ──

        /// Read the stored jobs and start working. `self` and `store` must
        /// stay in place until `close` returns.
        pub fn open(self: *Self, store: *StoreT, options: Options) Error!void {
            if (self.opened) return error.WrongState;
            self.store = store;
            self.options = options;
            self.stopping = false;
            self.lost_jobs = 0;
            for (&self.jobs) |*j| j.used = false;
            for (&self.files) |*f| f.used = false;
            try self.restore();
            self.opened = true;
            for (&self.lanes) |*lane| {
                lane.manager = self;
                lane.cancel.reset();
                lane.thread.start(run, lane) catch {
                    self.close();
                    return error.ThreadFailed;
                };
                lane.started = true;
            }
        }

        /// Stop; running jobs keep what they have and go on after `open`.
        pub fn close(self: *Self) void {
            if (!self.opened) return;
            self.mutex.lock();
            self.stopping = true;
            for (&self.lanes) |*lane| lane.cancel.request();
            self.mutex.unlock();
            self.wake.notify();
            for (&self.lanes) |*lane| {
                if (lane.started) lane.thread.join() catch {};
                lane.started = false;
            }
            self.opened = false;
        }

        pub fn setSpeedLimit(self: *Self, bytes_per_second: u64) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.options.speed_limit = bytes_per_second;
            self.paid_until = 0;
        }

        pub fn setMethod(self: *Self, method: Method) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.options.method = method;
        }

        // ── Commands ──

        /// Queue a job. `space` gets the figures behind NotEnoughSpace.
        pub fn add(self: *Self, spec: JobSpec, space: ?*Space) Error!u64 {
            if (spec.files.len == 0) return error.NoFiles;
            if (spec.url_prefix.len == 0 or spec.url_prefix[spec.url_prefix.len - 1] != '/') return error.InvalidUrl;
            {
                var host: [http.url_max]u8 = undefined;
                if (std.mem.findScalar(u8, spec.url_prefix, '?') != null) return error.InvalidUrl;
                _ = http.parseUrl(spec.url_prefix, &host) catch return error.InvalidUrl;
            }
            var full: [sys.path_max]u8 = undefined;
            const folder = std.mem.trimEnd(u8, sys.fullPath(spec.folder, &full) catch return error.DiskFailed, "\\/");
            if (folder.len < 3) return error.UnsafePath;
            if (spec.from.len != 0 and (spec.files.len != 1 or !safePath(spec.from))) return error.UnsafePath;
            if (spec.url_prefix.len > 1024 or folder.len > 512 or spec.label.len > 200 or spec.tag.len > 512) return error.TooLong;
            for (spec.files, 0..) |f, i| {
                if (!safePath(f.path)) return error.UnsafePath;
                for (spec.files[0..i]) |g| if (text.eqlFold(f.path, g.path)) return error.DuplicateFile;
            }
            self.mutex.lock();
            defer self.mutex.unlock();
            if (!self.opened or self.stopping) return error.WrongState;
            for (&self.jobs, 0..) |*j, i| {
                if (!j.used or j.done or j.failure != .none or j.want == .cancel) continue;
                if (text.eqlFold(j.folder(), folder) and self.sameFiles(i, spec.files)) return error.AlreadyQueued;
            }
            const slot = for (&self.jobs, 0..) |*j, i| {
                if (!j.used) break i;
            } else return error.Full;
            var unused: usize = 0;
            for (&self.files) |*f| unused += @intFromBool(!f.used);
            if (unused < spec.files.len) return error.Full;

            // Space, counting what is already here and what other jobs still
            // have to write to the same drive.
            var needed: u64 = self.options.reserve;
            for (spec.files) |f| needed +|= f.size -| self.onDisk(folder, f.path);
            needed +|= self.outstanding(folder[0], null);
            const free = sys.freeSpace(folder) catch return error.DiskFailed;
            if (space) |s| s.* = .{ .needed = needed, .free = free };
            if (needed > free) return error.NotEnoughSpace;

            const j = &self.jobs[slot];
            j.* = .{ .used = true, .id = sys.randomU64() | 1, .order = self.next_order, .authorize = spec.authorize, .replace = spec.replace, .created_ms = sys.unixMs(), .space_checked = true };
            self.next_order += 1;
            inline for (.{ .{ "url", spec.url_prefix }, .{ "folder", folder }, .{ "label", spec.label }, .{ "tag", spec.tag }, .{ "from", spec.from } }) |x| {
                @memcpy(@field(j, x[0] ++ "_buf")[0..x[1].len], x[1]);
                @field(j, x[0] ++ "_len") = @intCast(x[1].len);
            }
            var at: usize = 0;
            for (spec.files, 0..) |f, i| {
                while (self.files[at].used) at += 1;
                self.fillFile(at, slot, i, f);
            }
            self.persist(slot) catch |err| {
                self.drop(slot);
                return err;
            };
            self.wake.notify();
            return j.id;
        }

        fn fillFile(self: *Self, at: usize, slot: usize, index: usize, f: FileSpec) void {
            const row = &self.files[at];
            row.* = .{ .used = true, .job = @intCast(slot), .index = @intCast(index), .size = f.size, .digest = f.digest };
            @memcpy(row.path_buf[0..f.path.len], f.path);
            row.path_len = @intCast(f.path.len);
        }

        /// Keep what is there and stop.
        pub fn pause(self: *Self, id: u64) Error!void {
            return self.steer(id, .pause, false);
        }

        /// Go on after pause, cancel or failure.
        pub fn unpause(self: *Self, id: u64) Error!void {
            return self.steer(id, .run, false);
        }

        /// Like `unpause`, and change whether the token is sent.
        pub fn retry(self: *Self, id: u64, authorize: bool) Error!void {
            {
                self.mutex.lock();
                defer self.mutex.unlock();
                self.jobs[self.find(id) orelse return error.NotFound].authorize = authorize;
            }
            return self.steer(id, .run, false);
        }

        /// Go on, or try again, the way that is set now. `anew`: what is here
        /// is thrown away first. Only while nothing of it runs.
        pub fn goOn(self: *Self, id: u64, authorize: bool, anew: bool) Error!void {
            {
                self.mutex.lock();
                defer self.mutex.unlock();
                const slot = self.find(id) orelse return error.NotFound;
                const j = &self.jobs[slot];
                if (j.done or self.activeIn(slot) > 0 or (j.want == .run and j.failure == .none)) return error.WrongState;
                j.authorize = authorize;
                j.method = null;
                if (anew) self.discardParts(slot);
            }
            return self.steer(id, .run, false);
        }

        /// Stop for good. The partial files stay for a later resume unless
        /// `discard` is set.
        pub fn cancel(self: *Self, id: u64, discard: bool) Error!void {
            return self.steer(id, .cancel, discard);
        }

        fn steer(self: *Self, id: u64, want: Want, discard: bool) Error!void {
            self.mutex.lock();
            defer self.mutex.unlock();
            const slot = self.find(id) orelse return error.NotFound;
            const j = &self.jobs[slot];
            if (j.done) return error.WrongState;
            // Restarting while the workers still let go would race them.
            if (want == .run and j.want == .cancel and self.activeIn(slot) > 0) return error.WrongState;
            j.want = want;
            j.discard = discard;
            if (want == .run) {
                j.failure = .none;
                j.space_checked = false;
                j.running_since = 0;
                for (&self.files) |*f| if (f.used and f.job == slot) {
                    f.attempts = 0;
                    f.checksum_failures = 0;
                    f.not_before = 0;
                };
            } else for (&self.lanes) |*lane| if (lane.file) |f| {
                if (self.files[f].job == slot) lane.cancel.request();
            };
            try self.persist(slot);
            if (want == .cancel and discard and self.activeIn(slot) == 0) self.discardParts(slot);
            self.wake.notify();
        }

        /// Forget a job that has ended. Downloaded and partial files stay.
        pub fn remove(self: *Self, id: u64) Error!void {
            self.mutex.lock();
            defer self.mutex.unlock();
            const slot = self.find(id) orelse return error.NotFound;
            const j = &self.jobs[slot];
            const ended = j.done or j.failure != .none or j.want != .run;
            if (!ended or self.activeIn(slot) > 0) return error.WrongState;
            var key: [32]u8 = undefined;
            self.store.delete(.download, jobKey(j.id, &key)) catch return error.StoreFailed;
            self.forgetMarks(slot);
            self.drop(slot);
        }

        /// True while a job is writing, or will write, below `folder` (so its
        /// files must not be loaded or deleted).
        pub fn touches(self: *Self, folder: []const u8) bool {
            self.mutex.lock();
            defer self.mutex.unlock();
            for (&self.jobs, 0..) |*j, i| {
                if (!j.used or j.done or ((j.want != .run or j.failure != .none) and self.activeIn(i) == 0)) continue;
                const a = j.folder();
                const n = @min(a.len, folder.len);
                if (!text.eqlFold(a[0..n], folder[0..n])) continue;
                if (a.len == folder.len or (if (a.len > n) a[n] else folder[n]) == sys.separator) return true;
            }
            return false;
        }

        // ── Looking ──

        /// Jobs in the order they were added; fills as many as `out` holds.
        pub fn list(self: *Self, out: []Snapshot) []Snapshot {
            self.mutex.lock();
            defer self.mutex.unlock();
            var n: usize = 0;
            var after: u64 = 0;
            while (n < out.len) : (n += 1) {
                var best: ?usize = null;
                for (&self.jobs, 0..) |*j, i| {
                    if (j.used and j.order > after and (best == null or j.order < self.jobs[best.?].order)) best = i;
                }
                const slot = best orelse break;
                after = self.jobs[slot].order;
                self.look(slot, &out[n]);
            }
            return out[0..n];
        }

        pub fn get(self: *Self, id: u64) ?Snapshot {
            self.mutex.lock();
            defer self.mutex.unlock();
            var s: Snapshot = .{};
            self.look(self.find(id) orelse return null, &s);
            return s;
        }

        fn look(self: *Self, slot: usize, s: *Snapshot) void {
            const j = &self.jobs[slot];
            const now = sys.monotonicMs();
            s.* = .{ .id = j.id, .failure = j.failure, .method = j.method, .created_ms = j.created_ms, .label_len = j.label_len, .tag_len = j.tag_len };
            @memcpy(s.label_buf[0..j.label_len], j.label_buf[0..j.label_len]);
            @memcpy(s.tag_buf[0..j.tag_len], j.tag_buf[0..j.tag_len]);
            var running: u32 = 0;
            var checking: u32 = 0;
            var delayed = false;
            for (&self.files) |*f| if (f.used and f.job == slot) {
                s.files += 1;
                s.bytes +|= f.size;
                s.bytes_done +|= if (f.state == .done) f.size else @min(f.held, f.size);
                s.size_only = s.size_only or f.digest == .none;
                switch (f.state) {
                    .done => s.files_done += 1,
                    .running => running += 1,
                    .checking => checking += 1,
                    .waiting => delayed = delayed or f.not_before > now,
                }
            };
            const active = running + checking;
            s.state = if (j.done) .done else if (j.want == .cancel) (if (active > 0) .cancelling else .cancelled) else if (j.failure != .none and active == 0) .failed else if (j.want == .pause) (if (active > 0) .pausing else .paused) else if (running > 0) .running else if (checking > 0) .checking else if (delayed) .retrying else .queued;
            if (j.done) {
                s.percent = 100;
                s.bytes_done = s.bytes;
            } else s.percent = @intCast(@min(99, @as(u128, s.bytes_done) * 100 / @max(s.bytes, 1)));
            if (s.state == .running and now - j.sample_ms < 4000) {
                s.speed = j.speed;
                if (j.speed > 0 and j.running_since != 0 and now - j.running_since >= 3000) s.seconds_left = (s.bytes - s.bytes_done) / j.speed;
            }
        }

        // ── Shared state, under the mutex ──

        fn find(self: *const Self, id: u64) ?usize {
            for (&self.jobs, 0..) |*j, i| if (j.used and j.id == id) return i;
            return null;
        }

        fn activeIn(self: *const Self, slot: usize) usize {
            var n: usize = 0;
            for (&self.files) |*f| n += @intFromBool(f.used and f.job == slot and (f.state == .running or f.state == .checking));
            return n;
        }

        fn drop(self: *Self, slot: usize) void {
            for (&self.files) |*f| if (f.job == slot) {
                f.used = false;
            };
            self.jobs[slot].used = false;
        }

        fn sameFiles(self: *const Self, slot: usize, files: []const FileSpec) bool {
            var n: usize = 0;
            for (&self.files) |*f| {
                if (!f.used or f.job != slot) continue;
                n += 1;
                if (f.index >= files.len or !text.eqlFold(files[f.index].path, f.path())) return false;
            }
            return n == files.len;
        }

        fn onDisk(_: *Self, folder: []const u8, path: []const u8) u64 {
            var a: [sys.path_max]u8 = undefined;
            var b: [sys.path_max]u8 = undefined;
            const target = sys.join(&a, folder, path) catch return 0;
            if (sys.stat(target)) |s| return s.size else |_| {}
            return (sys.stat(partPath(target, &b) orelse return 0) catch return 0).size;
        }

        /// Bytes still to be written to a drive by jobs that want to run.
        fn outstanding(self: *Self, drive: u8, except: ?usize) u64 {
            var n: u64 = 0;
            for (&self.files) |*f| {
                if (!f.used or f.state == .done or (except != null and f.job == except.?)) continue;
                const j = &self.jobs[f.job];
                if (j.want == .run and j.failure == .none and std.ascii.toLower(j.folder()[0]) == std.ascii.toLower(drive)) n +|= f.size -| f.held;
            }
            return n;
        }

        fn discardParts(self: *Self, slot: usize) void {
            const j = &self.jobs[slot];
            for (&self.files) |*f| {
                if (!f.used or f.job != slot or f.state == .done) continue;
                f.held = 0;
                if (self.wantedElsewhere(slot, f.path())) continue;
                var a: [sys.path_max]u8 = undefined;
                var b: [sys.path_max]u8 = undefined;
                const target = sys.join(&a, j.folder(), f.path()) catch continue;
                sys.removeFile(partPath(target, &b) orelse continue) catch {};
                sys.removeFile(indexPath(target, &b) orelse continue) catch {};
            }
        }

        /// Another unfinished job shares this file (a projector used by two
        /// quantizations).
        fn wantedElsewhere(self: *const Self, slot: usize, path: []const u8) bool {
            for (&self.files) |*f| {
                if (!f.used or f.job == slot or f.state == .done) continue;
                const j = &self.jobs[f.job];
                if (j.want != .cancel and text.eqlFold(f.path(), path) and text.eqlFold(j.folder(), self.jobs[slot].folder())) return true;
            }
            return false;
        }

        // ── On disk ──

        fn jobKey(id: u64, out: *[32]u8) []const u8 {
            return std.fmt.bufPrint(out, "{x:0>16}", .{id}) catch unreachable;
        }
        fn markKey(id: u64, index: u32, out: *[32]u8) []const u8 {
            return std.fmt.bufPrint(out, "{x:0>16}/{d}", .{ id, index }) catch unreachable;
        }

        const Bytes = struct {
            buf: []u8,
            n: usize = 0,
            fn put(self: *Bytes, bytes: []const u8) void {
                @memcpy(self.buf[self.n..][0..bytes.len], bytes);
                self.n += bytes.len;
            }
            fn int(self: *Bytes, comptime T: type, v: T) void {
                std.mem.writeInt(T, self.buf[self.n..][0..@sizeOf(T)], v, .little);
                self.n += @sizeOf(T);
            }
            fn str(self: *Bytes, s: []const u8) void {
                self.int(u16, @intCast(s.len));
                self.put(s);
            }
            fn take(self: *Bytes, len: usize) ?[]const u8 {
                if (len > self.buf.len - self.n) return null;
                defer self.n += len;
                return self.buf[self.n..][0..len];
            }
            fn takeInt(self: *Bytes, comptime T: type) ?T {
                return std.mem.readInt(T, (self.take(@sizeOf(T)) orelse return null)[0..@sizeOf(T)], .little);
            }
            fn takeStr(self: *Bytes) ?[]const u8 {
                return self.take(self.takeInt(u16) orelse return null);
            }
        };

        fn persist(self: *Self, slot: usize) Error!void {
            const j = &self.jobs[slot];
            // The buffer holds every file there can be.
            var b: Bytes = .{ .buf = &self.record };
            b.int(u8, 1);
            for ([_]u8{ @backingInt(j.want), @intFromBool(j.discard), @intFromBool(j.done), @intFromBool(j.authorize), @intFromBool(j.replace), @backingInt(j.failure) }) |v| b.int(u8, v);
            b.int(i64, j.created_ms);
            b.int(u64, j.order);
            b.str(j.url());
            b.str(j.folder());
            b.str(j.label_buf[0..j.label_len]);
            b.str(j.tag_buf[0..j.tag_len]);
            const count_at = b.n;
            b.int(u32, 0);
            var count: u32 = 0;
            for (&self.files) |*f| if (f.used and f.job == slot) {
                count += 1;
                b.int(u32, f.index);
                b.int(u64, f.size);
                b.str(f.path());
                switch (f.digest) {
                    .none => b.int(u8, 0),
                    .sha256 => |d| {
                        b.int(u8, 1);
                        b.put(&d);
                    },
                    .git_sha1 => |d| {
                        b.int(u8, 2);
                        b.put(&d);
                    },
                }
            };
            std.mem.writeInt(u32, self.record[count_at..][0..4], count, .little);
            // (records of before end here)
            b.int(u8, if (j.method) |m| @backingInt(m) + 1 else 0);
            b.str(j.from_buf[0..j.from_len]);
            var key: [32]u8 = undefined;
            self.store.put(.download, jobKey(j.id, &key), self.record[0..b.n]) catch return error.StoreFailed;
        }

        fn restore(self: *Self) Error!void {
            var at: usize = 0;
            var key: [256]u8 = undefined;
            while (self.store.nextKey(.download, &at, &key) catch return error.StoreFailed) |k| {
                if (k.len != 16) continue;
                const id = std.fmt.parseInt(u64, k, 16) catch continue;
                const value = (self.store.get(.download, k, &self.record) catch {
                    self.lost_jobs += 1;
                    continue;
                }) orelse continue;
                const slot = for (&self.jobs, 0..) |*j, i| {
                    if (!j.used) break i;
                } else return error.Full;
                self.jobs[slot] = .{ .used = true, .id = id };
                if (!(try self.decode(slot, value))) {
                    self.drop(slot);
                    self.lost_jobs += 1;
                    continue;
                }
                const j = &self.jobs[slot];
                self.next_order = @max(self.next_order, j.order + 1);
                if (!self.options.resume_on_open and !j.done and j.want == .run) j.want = .pause;
                self.recall(slot);
                // A cancel that was interrupted before its clean-up.
                if (j.want == .cancel and j.discard) self.discardParts(slot);
            }
        }

        fn decode(self: *Self, slot: usize, value: []u8) Error!bool {
            const j = &self.jobs[slot];
            var b: Bytes = .{ .buf = value };
            const head = b.take(7) orelse return false;
            if (head[0] != 1 or head[1] > 2) return false;
            j.want = @fromBackingInt(@intCast(head[1]));
            j.discard = head[2] != 0;
            j.done = head[3] != 0;
            j.authorize = head[4] != 0;
            j.replace = head[5] != 0;
            j.failure = @fromBackingInt(@intCast(head[6]));
            j.created_ms = b.takeInt(i64) orelse return false;
            j.order = b.takeInt(u64) orelse return false;
            inline for (.{ "url", "folder", "label", "tag" }) |name| {
                const s = b.takeStr() orelse return false;
                if (s.len > @field(j, name ++ "_buf").len) return false;
                @memcpy(@field(j, name ++ "_buf")[0..s.len], s);
                @field(j, name ++ "_len") = @intCast(s.len);
            }
            if (j.folder_len < 3) return false;
            const count = b.takeInt(u32) orelse return false;
            var at: usize = 0;
            for (0..count) |_| {
                const index = b.takeInt(u32) orelse return false;
                const size = b.takeInt(u64) orelse return false;
                const path = b.takeStr() orelse return false;
                if (!safePath(path)) return false;
                const digest: Digest = switch (b.takeInt(u8) orelse return false) {
                    0 => .none,
                    1 => .{ .sha256 = (b.take(32) orelse return false)[0..32].* },
                    2 => .{ .git_sha1 = (b.take(20) orelse return false)[0..20].* },
                    else => return false,
                };
                while (at < self.files.len and self.files[at].used) at += 1;
                if (at == self.files.len) return error.Full;
                self.fillFile(at, slot, index, .{ .path = path, .size = size, .digest = digest });
            }
            j.method = switch (b.takeInt(u8) orelse 0) {
                1 => .https,
                2 => .xet,
                3 => .automatic,
                else => null,
            };
            const from = b.takeStr() orelse "";
            if (from.len != 0) {
                if (count != 1 or !safePath(from)) return false;
                @memcpy(j.from_buf[0..from.len], from);
                j.from_len = @intCast(from.len);
            }
            return count > 0;
        }

        /// After a restart: which files were finished, and how much of the
        /// others is here. The exact amount is settled when each is resumed.
        fn recall(self: *Self, slot: usize) void {
            const j = &self.jobs[slot];
            for (&self.files) |*f| {
                if (!f.used or f.job != slot) continue;
                if (j.done) {
                    f.state = .done;
                    continue;
                }
                var a: [sys.path_max]u8 = undefined;
                var b: [sys.path_max]u8 = undefined;
                const target = sys.join(&a, j.folder(), f.path()) catch continue;
                var key: [32]u8 = undefined;
                var mark: [16]u8 = undefined;
                const known = self.store.get(.download, markKey(j.id, f.index, &key), &mark) catch null;
                if (known) |m| if (m.len == 16) if (sys.stat(target)) |s| {
                    if (s.size == f.size and s.size == std.mem.readInt(u64, m[0..8], .little) and s.modified_ms == std.mem.readInt(i64, m[8..16], .little)) {
                        f.state = .done;
                        f.held = f.size;
                        continue;
                    }
                } else |_| {};
                if (sys.stat(partPath(target, &b) orelse continue)) |s| f.held = @min(s.size, f.size) else |_| {}
            }
        }

        /// Note that a file is finished, so a restart need not hash it again.
        /// Losing the note costs time, nothing else.
        fn markDone(self: *Self, j: *const Job, f: *const File, target: []const u8) void {
            const s = sys.stat(target) catch return;
            var mark: [16]u8 = undefined;
            std.mem.writeInt(u64, mark[0..8], s.size, .little);
            std.mem.writeInt(i64, mark[8..16], s.modified_ms, .little);
            var key: [32]u8 = undefined;
            self.store.putLazy(.download, markKey(j.id, f.index, &key), &mark) catch {};
        }

        fn forgetMarks(self: *Self, slot: usize) void {
            for (&self.files) |*f| if (f.used and f.job == slot) {
                var key: [32]u8 = undefined;
                self.store.delete(.download, markKey(self.jobs[slot].id, f.index, &key)) catch {};
            };
        }

        // ── Workers ──

        fn run(raw: ?*anyopaque) void {
            const lane: *Lane = @ptrCast(@alignCast(raw.?));
            const self = lane.manager;
            while (true) {
                const epoch = self.wake.epoch.load(.acquire);
                self.mutex.lock();
                if (self.stopping) return self.mutex.unlock();
                const picked = self.pick();
                if (picked) |f| {
                    lane.file = f;
                    lane.cancel.reset();
                    self.files[f].state = .checking;
                }
                self.mutex.unlock();
                const f = picked orelse {
                    self.wake.wait(epoch, 250);
                    continue;
                };
                const outcome = self.fetch(lane, f);
                self.settle(lane, f, outcome);
            }
        }

        /// The next file to work on: oldest job first, files in order.
        fn pick(self: *Self) ?usize {
            const now = sys.monotonicMs();
            var best: ?usize = null;
            for (&self.files, 0..) |*f, i| {
                if (!f.used or f.state != .waiting or f.not_before > now) continue;
                const j = &self.jobs[f.job];
                if (j.want != .run or j.failure != .none) continue;
                if (best) |b| {
                    const k = &self.jobs[self.files[b].job];
                    if (k.order < j.order or (k.order == j.order and self.files[b].index < f.index)) continue;
                }
                // Two jobs may share a file: the second waits, and then finds
                // it finished.
                const taken = for (&self.lanes) |*lane| {
                    const g = &self.files[lane.file orelse continue];
                    if (text.eqlFold(g.path(), f.path()) and text.eqlFold(self.jobs[g.job].folder(), j.folder())) break true;
                } else false;
                if (!taken) best = i;
            }
            const j = &self.jobs[self.files[best orelse return null].job];
            if (!j.space_checked) {
                var needed: u64 = self.options.reserve;
                for (&self.files) |*f| if (f.used and f.job == self.files[best.?].job and f.state != .done) {
                    needed +|= f.size -| f.held;
                };
                if ((sys.freeSpace(j.folder()) catch std.math.maxInt(u64)) < needed) {
                    j.failure = .disk_full;
                    self.persist(self.files[best.?].job) catch {};
                    return null;
                }
                j.space_checked = true;
            }
            if (j.running_since == 0) {
                j.running_since = now;
                j.sample_ms = now;
                j.sample_bytes = j.received;
                j.speed = 0;
            }
            return best;
        }

        const Outcome = union(enum) { done, stopped, failed: Failure };

        fn settle(self: *Self, lane: *Lane, index: usize, outcome: Outcome) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            const f = &self.files[index];
            const slot = f.job;
            const j = &self.jobs[slot];
            lane.file = null;
            f.state = .waiting;
            switch (outcome) {
                .stopped => {},
                .done => {
                    f.state = .done;
                    f.held = f.size;
                    var a: [sys.path_max]u8 = undefined;
                    if (sys.join(&a, j.folder(), f.path())) |target| self.markDone(j, f, target) else |_| {}
                    const all = for (&self.files) |*g| {
                        if (g.used and g.job == slot and g.state != .done) break false;
                    } else true;
                    if (all) {
                        j.done = true;
                        j.failure = .none;
                        j.want = .run;
                        // Should this not reach the disk, the next start
                        // finds every file finished and says so again.
                        self.persist(slot) catch {};
                        self.forgetMarks(slot);
                    }
                },
                .failed => |why| {
                    if (lane.progressed) f.attempts = 0;
                    f.attempts += 1;
                    if (why == .checksum) f.checksum_failures += 1;
                    const again = switch (why) {
                        .offline, .timed_out, .server_error, .rate_limited => f.attempts < self.options.attempts,
                        // (what made no sense twice will hardly do so later)
                        .bad_answer => f.attempts < @min(self.options.attempts, 3),
                        .checksum => f.checksum_failures < 2,
                        else => false,
                    };
                    if (again) {
                        const step = @min(self.options.backoff_max_ms, @as(u64, self.options.backoff_ms) << @intCast(@min(f.attempts - 1, 20)));
                        // Up to a quarter more, so many clients do not return
                        // in step.
                        f.not_before = sys.monotonicMs() + @max(step + sys.randomU64() % (step / 4 + 1), lane.wait_ms);
                    } else if (j.failure == .none) {
                        j.failure = why;
                        for (&self.lanes) |*other| if (other.file) |o| {
                            if (self.files[o].job == slot) other.cancel.request();
                        };
                        self.persist(slot) catch {};
                    }
                },
            }
            if (self.activeIn(slot) == 0) {
                j.running_since = 0;
                if (j.want == .cancel and j.discard) self.discardParts(slot);
            }
            self.wake.notify();
        }

        // ── One file, without the mutex ──
        // The job's and file's descriptions do not change while a worker
        // holds the file; only the counters do, and those take the mutex.

        fn fetch(self: *Self, lane: *Lane, index: usize) Outcome {
            const f = &self.files[index];
            const j = &self.jobs[f.job];
            lane.fault = .none;
            lane.wait_ms = 0;
            lane.progressed = false;
            lane.restart = false;
            const target = sys.join(&lane.target_buf, j.folder(), f.path()) catch return .{ .failed = .unsafe_path };
            if (!plainFolders(j.folder(), f.path())) return .{ .failed = .unsafe_path };
            sys.makeDirs(sys.dirName(target)) catch return .{ .failed = .disk_error };

            var replacing = false;
            if (sys.stat(target)) |s| {
                if (s.directory) return .{ .failed = .file_exists };
                const same = s.size == f.size and (self.hashFile(lane, target, f) catch |err| return if (err == error.Cancelled) .stopped else .{ .failed = .disk_error });
                if (same) return .done;
                if (!j.replace) return .{ .failed = .file_exists };
                replacing = true;
            } else |err| if (err != error.NotFound) return .{ .failed = .disk_error };

            const got = self.transfer(lane, index, target);
            lane.part.close();
            lane.index.close();
            lane.hasher.deinit();
            if (lane.restart) {
                removeParts(target);
                self.setHeld(index, 0, false);
            }
            switch (got) {
                .done => {},
                else => return got,
            }
            // Complete and checked: give it its name.
            var pb: [sys.path_max]u8 = undefined;
            var n1: sys.PathBuf = undefined;
            var n2: sys.PathBuf = undefined;
            const from = sys.native(partPath(target, &pb) orelse return .{ .failed = .unsafe_path }, &n1) catch return .{ .failed = .unsafe_path };
            const to = sys.native(target, &n2) catch return .{ .failed = .unsafe_path };
            if (replacing) {
                db_file.replaceAtomic(from, to) catch return .{ .failed = .disk_error };
            } else db_file.publishNew(from, to) catch return .{ .failed = if (sys.exists(target)) .file_exists else .disk_error };
            sys.removeFile(indexPath(target, &pb) orelse return .done) catch {};
            return .done;
        }

        fn removeParts(target: []const u8) void {
            var b: [sys.path_max]u8 = undefined;
            // The index first: without it the data is not trusted.
            sys.removeFile(indexPath(target, &b) orelse return) catch {};
            sys.removeFile(partPath(target, &b) orelse return) catch {};
        }

        /// No folder between the job's own and the file may be a link that
        /// leads elsewhere.
        fn plainFolders(folder: []const u8, path: []const u8) bool {
            var at: usize = 0;
            while (std.mem.findScalarPos(u8, path, at, '/')) |i| : (at = i + 1) {
                var a: [sys.path_max]u8 = undefined;
                const p = sys.join(&a, folder, path[0..i]) catch return false;
                const s = sys.stat(p) catch |err| return err == error.NotFound;
                if (s.reparse or !s.directory) return false;
            }
            return true;
        }

        fn startHash(lane: *Lane, f: *const File) error{HashFailed}!void {
            lane.hasher = try hashing.Hasher.init(if (f.digest == .git_sha1) .sha1 else .sha256);
            if (f.digest == .git_sha1) {
                var head: [32]u8 = undefined;
                try lane.hasher.update(std.fmt.bufPrint(&head, "blob {d}\x00", .{f.size}) catch unreachable);
            }
        }

        fn hashMatches(lane: *Lane, f: *const File) error{HashFailed}!bool {
            var out: [32]u8 = undefined;
            const got = try lane.hasher.final(&out);
            return switch (f.digest) {
                .none => true,
                .sha256 => |*d| std.mem.eql(u8, d, got),
                .git_sha1 => |*d| std.mem.eql(u8, d, got),
            };
        }

        fn hashFile(_: *Self, lane: *Lane, path: []const u8, f: *const File) error{ Cancelled, Disk }!bool {
            if (f.digest == .none) return true;
            startHash(lane, f) catch return error.Disk;
            defer lane.hasher.deinit();
            var file = sys.openRead(path) catch return error.Disk;
            defer file.close();
            var at: u64 = 0;
            while (at < f.size) {
                if (lane.cancel.requested()) return error.Cancelled;
                const n = file.readAt(at, &lane.buf) catch return error.Disk;
                if (n == 0) return false;
                lane.hasher.update(lane.buf[0..n]) catch return error.Disk;
                at += n;
            }
            return hashMatches(lane, f) catch error.Disk;
        }

        /// Open the partial file, keep the part that checks out, and leave
        /// the hash state at its end.
        fn openPart(self: *Self, lane: *Lane, index: usize, target: []const u8) !void {
            const f = &self.files[index];
            var pb: [sys.path_max]u8 = undefined;
            var nb: sys.PathBuf = undefined;
            lane.part = try db_file.File.open(try sys.native(partPath(target, &pb) orelse return error.PathTooLong, &nb));
            lane.index = try db_file.File.open(try sys.native(indexPath(target, &pb) orelse return error.PathTooLong, &nb));
            lane.stored = 0;
            lane.buf_len = 0;
            lane.known_etag = null;
            var head: [index_head]u8 = undefined;
            var entries: u64 = 0;
            const part_len = try lane.part.length();
            const usable = blk: {
                if (try lane.index.readAt(0, &head) != head.len) break :blk false;
                const etag = std.mem.readInt(u64, head[24..32], .little);
                if (!std.mem.eql(u8, &head, &indexHeader(f.size, f.digest, etag))) break :blk false;
                if (f.digest == .none) lane.known_etag = etag;
                break :blk true;
            };
            while (usable) : (entries += 1) {
                if (lane.cancel.requested()) return error.Cancelled;
                var e: [index_entry]u8 = undefined;
                if (try lane.index.readAt(index_head + entries * index_entry, &e) != e.len) break;
                const len = std.mem.readInt(u32, e[0..4], .little);
                if (len == 0 or len > chunk or lane.stored + len > @min(part_len, f.size)) break;
                if (try lane.part.readAt(lane.stored, lane.buf[0..len]) != len) break;
                if (!std.mem.eql(u8, &e, &indexEntry(lane.stored, lane.buf[0..len]))) break;
                try lane.hasher.update(lane.buf[0..len]);
                lane.stored += len;
                self.setHeld(index, lane.stored, false);
            }
            if (part_len != lane.stored) try lane.part.truncate(lane.stored);
            if (usable) {
                const end = index_head + entries * index_entry;
                if (try lane.index.length() != end) try lane.index.truncate(end);
            } else try lane.index.truncate(0);
            self.setHeld(index, lane.stored, false);
        }

        fn transfer(self: *Self, lane: *Lane, index: usize, target: []const u8) Outcome {
            const f = &self.files[index];
            const j = &self.jobs[f.job];
            startHash(lane, f) catch return .{ .failed = .disk_error };
            self.openPart(lane, index, target) catch |err| {
                if (err == error.Cancelled) return .stopped;
                return .{ .failed = self.diskFault(j.folder()) };
            };
            if (lane.stored < f.size) {
                const failed = self.request(lane, j, f);
                // Whatever arrived is worth keeping, whatever ended it.
                if (!lane.restart) flush(lane, f) catch return .{ .failed = self.diskFault(j.folder()) };
                self.setHeld(index, lane.stored, false);
                if (failed) |why| return .{ .failed = why };
                if (lane.stored < f.size) return if (lane.cancel.requested()) .stopped else .{ .failed = .offline };
            } else if (lane.cancel.requested()) return .stopped;
            const good = hashMatches(lane, f) catch return .{ .failed = .disk_error };
            if (!good) {
                lane.restart = true;
                return .{ .failed = .checksum };
            }
            lane.part.sync() catch return .{ .failed = .disk_error };
            return .done;
        }

        fn diskFault(_: *Self, folder: []const u8) Failure {
            const free = sys.freeSpace(folder) catch return .disk_error;
            return if (free < 4 * chunk) .disk_full else .disk_error;
        }

        /// Null when the transfer ended without a fault worth naming (done,
        /// or cancelled).
        fn request(self: *Self, lane: *Lane, j: *const Job, f: *const File) ?Failure {
            var b: text.Builder = .{ .buf = &lane.url };
            b.put(j.url()) catch return .unsafe_path;
            b.encoded(if (j.from_len != 0) j.from_buf[0..j.from_len] else f.path(), true) catch return .unsafe_path;
            defer lane.secret.wipe();
            const have_token = j.authorize and self.options.token_fn != null and self.options.token_fn.?(self.options.token_ctx, &lane.secret);
            lane.skip = 0;
            lane.flushed_ms = sys.monotonicMs();
            self.mutex.lock();
            const method = j.method orelse self.options.method;
            if (j.method == null) {
                self.jobs[f.job].method = method;
                self.persist(f.job) catch {};
            }
            self.mutex.unlock();
            // (only large files are kept as pieces, and those have this sum)
            if (method != .https and f.digest == .sha256) {
                lane.by_pieces.run(&lane.exchange, .{
                    .prefix = j.url(),
                    .url = b.text(),
                    .start = lane.stored,
                    .size = f.size,
                    .bearer = if (have_token) lane.secret.reveal() else "",
                    .cancel = &lane.cancel,
                    .idle_ms = self.options.idle_ms,
                    .roots_fn = self.options.roots_fn,
                }, .{ .ctx = lane, .on_data = onData }) catch |err| {
                    if (lane.fault != .none) return lane.fault;
                    if (err == error.Cancelled or err == error.Stopped) return null;
                    if (err != error.NotOffered and method == .xet) return switch (err) {
                        error.TimedOut => .timed_out,
                        error.Refused => if (have_token) .forbidden else .needs_token,
                        error.NotFound => .not_found,
                        error.RateLimited => .rate_limited,
                        error.ServerError => .server_error,
                        error.BadAnswer => .bad_answer,
                        else => .offline,
                    };
                    // The plain way goes on from what is here.
                    flush(lane, f) catch return self.diskFault(j.folder());
                    if (lane.stored == f.size) return null;
                };
                if (lane.stored + lane.buf_len == f.size) return null;
            }
            const result = lane.exchange.run(.{
                .url = b.text(),
                .bearer = if (have_token) lane.secret.reveal() else "",
                .range = if (lane.stored > 0) .{ .start = lane.stored } else null,
                .idle_ms = self.options.idle_ms,
                .cancel = &lane.cancel,
                .roots_fn = self.options.roots_fn,
            }, .{ .ctx = lane, .on_head = onHead, .on_data = onData });
            if (lane.fault != .none) return lane.fault;
            _ = result catch |err| return switch (err) {
                error.Cancelled, error.Stopped => null,
                error.Timeout => .timed_out,
                error.InvalidUrl, error.InsecureUrl, error.InvalidHeader => .not_found,
                error.BadResponse, error.UnsupportedEncoding, error.TooManyRedirects, error.HeadTooLarge, error.BodyTooLarge => .bad_answer,
                else => .offline,
            };
            return null;
        }

        fn onHead(ctx: *anyopaque, head: *const http_types.Response) bool {
            const lane: *Lane = @ptrCast(@alignCast(ctx));
            const f = &lane.manager.files[lane.file.?];
            lane.fault = judge(lane, f, head);
            return lane.fault == .none;
        }

        fn judge(lane: *Lane, f: *const File, head: *const http_types.Response) Failure {
            switch (head.status) {
                200, 206 => {},
                401 => return .needs_token,
                403, 451 => return .forbidden,
                404, 410 => return .not_found,
                416 => {
                    // What we hold does not fit the server's file.
                    lane.restart = true;
                    return .bad_answer;
                },
                408, 429, 503 => {
                    if (head.header("retry-after")) |v| lane.wait_ms = @min(text.parseU64(v) orelse 0, 3600) * 1000;
                    return if (head.status == 429) .rate_limited else .server_error;
                },
                else => return if (head.status >= 500) .server_error else .bad_answer,
            }
            const etag = if (head.header("etag")) |v| std.hash.XxHash64.hash(0, v) else 0;
            lane.etag = etag;
            if (lane.stored > 0) if (lane.known_etag) |known| if (known != etag) {
                lane.restart = true;
                return .bad_answer;
            };
            const length = if (head.header("content-length")) |v| text.parseU64(v) else null;
            if (head.status == 206) {
                if (lane.stored == 0) return .bad_answer;
                const r = parseContentRange(head.header("content-range") orelse return .bad_answer) orelse return .bad_answer;
                if (r.start != lane.stored) return .bad_answer;
                if (r.total) |t| if (t != f.size) return .file_changed;
                return .none;
            }
            if (length) |n| if (n != f.size) return .file_changed;
            lane.skip = lane.stored;
            return .none;
        }

        fn onData(ctx: *anyopaque, received: []const u8) bool {
            const lane: *Lane = @ptrCast(@alignCast(ctx));
            const self = lane.manager;
            const index = lane.file.?;
            const f = &self.files[index];
            var bytes = received;
            const over = @min(lane.skip, bytes.len);
            lane.skip -= over;
            bytes = bytes[@intCast(over)..];
            if (bytes.len > f.size - lane.stored - lane.buf_len) {
                lane.fault = .file_changed;
                return false;
            }
            if (bytes.len > 0) lane.progressed = true;
            const count = bytes.len;
            while (bytes.len > 0) {
                const n = @min(bytes.len, lane.buf.len - lane.buf_len);
                @memcpy(lane.buf[lane.buf_len..][0..n], bytes[0..n]);
                lane.buf_len += n;
                bytes = bytes[n..];
                // Slow downloads are written every few seconds too, so a
                // crash costs seconds and not a whole piece.
                if (lane.buf_len == lane.buf.len or sys.monotonicMs() - lane.flushed_ms > 5000) flush(lane, f) catch {
                    lane.fault = self.diskFault(self.jobs[f.job].folder());
                    return false;
                };
            }
            self.setHeld(index, lane.stored + lane.buf_len, true);
            return self.payFor(lane, count + over);
        }

        fn flush(lane: *Lane, f: *const File) !void {
            lane.flushed_ms = sys.monotonicMs();
            if (lane.buf_len == 0) return;
            const bytes = lane.buf[0..lane.buf_len];
            if (try lane.index.length() == 0) try lane.index.appendAll(&indexHeader(f.size, f.digest, lane.etag));
            // Data first. If the index gets ahead of it all the same, the
            // check on resume notices.
            try lane.part.appendAll(bytes);
            try lane.index.appendAll(&indexEntry(lane.stored, bytes));
            try lane.hasher.update(bytes);
            lane.stored += bytes.len;
            lane.buf_len = 0;
        }

        fn setHeld(self: *Self, index: usize, held: u64, arriving: bool) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            const f = &self.files[index];
            const j = &self.jobs[f.job];
            if (arriving) {
                j.received += held -| f.held;
                f.state = .running;
                const now = sys.monotonicMs();
                const span = now - j.sample_ms;
                if (span >= 500) {
                    const rate = (j.received - j.sample_bytes) * 1000 / span;
                    j.speed = if (j.speed == 0) rate else (j.speed * 7 + rate * 3) / 10;
                    j.sample_ms = now;
                    j.sample_bytes = j.received;
                }
            }
            f.held = held;
        }

        /// Wait as the speed limit demands; false when cancelled.
        fn payFor(self: *Self, lane: *Lane, bytes: u64) bool {
            self.mutex.lock();
            const limit = self.options.speed_limit;
            const now = sys.monotonicMs();
            var until = now;
            if (limit > 0) {
                self.paid_until = @max(self.paid_until, now) + (bytes * 1000 + limit - 1) / limit;
                until = self.paid_until;
            }
            self.mutex.unlock();
            while (!lane.cancel.requested()) {
                const t = sys.monotonicMs();
                if (t + 10 >= until) return true;
                worker.sleepMicroseconds(@min((until - t) * 1000, 50_000));
            }
            return false;
        }
    };
}

const ContentRange = struct { start: u64, total: ?u64 };

/// "bytes 5-9/10"; the total may be "*".
fn parseContentRange(v: []const u8) ?ContentRange {
    if (v.len < 6 or !text.eqlFold(v[0..6], "bytes ")) return null;
    const dash = std.mem.findScalar(u8, v, '-') orelse return null;
    const slash = std.mem.findScalar(u8, v, '/') orelse return null;
    if (dash > slash) return null;
    const start = text.parseU64(v[6..dash]) orelse return null;
    const end = text.parseU64(v[dash + 1 .. slash]) orelse return null;
    if (end < start) return null;
    const total: ?u64 = if (std.mem.eql(u8, v[slash + 1 ..], "*")) null else text.parseU64(v[slash + 1 ..]) orelse return null;
    if (total) |t| if (end >= t) return null;
    return .{ .start = start, .total = total };
}
