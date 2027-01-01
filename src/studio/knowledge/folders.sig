//! Linked folders: a folder whose readable files are kept in a knowledge
//! base. Follows .gitignore, skips what programs make, and says why a file
//! was left out. Nothing in the folder is ever changed. Folders that hold
//! keys, the system or a whole home are refused, and links are not followed.
const std = @import("std");
const services = @import("studio_services");
const base = @import("base.sig");
const extract = @import("extract.sig");
const sys = services.sys;
const mac = @import("builtin").os.tag == .macos;

pub const max_files = 10_000;
pub const max_text = 20 << 20;
pub const max_depth = 24;

pub const LinkError = sys.Error || error{ NotAFolder, WholeDrive, HomeFolder, SystemFolder, SecretFolder, IsALink };

pub fn explainLink(err: LinkError) []const u8 {
    return switch (err) {
        error.NotAFolder, error.NotFound => "This folder does not exist.",
        error.WholeDrive => if (mac) "A whole disk cannot be linked. Choose a folder on it." else "A whole drive cannot be linked. Choose a folder in it.",
        error.HomeFolder => "Your whole user folder cannot be linked. Choose a folder in it.",
        error.SystemFolder => if (mac) "Folders of macOS and of programs cannot be linked." else "Folders of Windows and of programs cannot be linked.",
        error.SecretFolder => "This folder may hold keys and passwords and cannot be linked.",
        error.IsALink => "This is a link to another folder. Choose the folder itself.",
        error.AccessDenied => "This folder may not be opened.",
        error.PathTooLong, error.InvalidPath => "The path is not valid.",
        error.IoFailed => "The folder could not be read.",
    };
}

const secret_folders = [_][]const u8{ ".ssh", ".gnupg", ".aws", ".azure", ".kube", ".docker", ".config", ".password-store", ".gcloud", "gcloud", "credentials", "protect", "vault" };
const skipped_folders = [_][]const u8{ "node_modules", "__pycache__", "venv", "target", "zig-out", "zig-cache", "sig-out", "sig-cache", "bower_components", "$recycle.bin", "system volume information" };

fn within(path: []const u8, parent: []const u8) bool {
    if (parent.len == 0 or !std.ascii.startsWithIgnoreCase(path, parent)) return false;
    return path.len == parent.len or path[parent.len] == sys.separator;
}

/// May this folder be linked? Gives its full path.
pub fn check(path: []const u8, out: []u8) LinkError![]const u8 {
    if (mac) return checkMac(path, out);
    const full = std.mem.trimEnd(u8, try sys.fullPath(path, out), "\\");
    if (full.len <= 2 or std.mem.startsWith(u8, full, "\\\\.") or std.mem.startsWith(u8, full, "\\\\?")) return error.WholeDrive;
    // \\server\share is as much as a drive.
    if (std.mem.startsWith(u8, full, "\\\\") and std.mem.countScalar(u8, full[2..], '\\') < 2) return error.WholeDrive;
    var buf: [sys.path_max]u8 = undefined;
    if (sys.env("USERPROFILE", &buf)) |home| {
        if (within(home, full)) return error.HomeFolder;
        if (within(full, home) and full.len > home.len) {
            const first = full[home.len + 1 ..];
            // Programs keep their secrets there. The temporary folder is fine.
            var t: [sys.path_max]u8 = undefined;
            const temp = std.mem.trimEnd(u8, sys.tempDir(&t) catch "", "\\");
            if (std.ascii.startsWithIgnoreCase(first, "AppData") and !within(full, temp)) return error.SecretFolder;
        }
    }
    inline for (.{ "SystemRoot", "ProgramFiles", "ProgramFiles(x86)", "ProgramData" }) |name| {
        if (sys.env(name, &buf)) |dir| if (within(full, dir) or within(dir, full)) return error.SystemFolder;
    }
    var parts = std.mem.tokenizeScalar(u8, full, '\\');
    while (parts.next()) |p| for (secret_folders) |s| if (std.ascii.eqlIgnoreCase(p, s)) return error.SecretFolder;
    const st = try sys.stat(full);
    if (!st.directory) return error.NotAFolder;
    if (st.reparse) return error.IsALink;
    return full;
}

/// The same on a Mac, asked of the folder's real place: a link on the way
/// there changes nothing.
fn checkMac(path: []const u8, out: []u8) LinkError![]const u8 {
    var asked: [sys.path_max]u8 = undefined;
    const plain = std.mem.trimEnd(u8, try sys.fullPath(path, &asked), "/");
    if (plain.len == 0) return error.WholeDrive;
    if (std.mem.findScalar(u8, plain, 0) != null) return error.InvalidPath;
    const st = try sys.stat(plain);
    var real: [sys.path_max]u8 = undefined;
    const full = try realPath(plain, &real);
    if (full.len <= 1) return error.WholeDrive;
    if (within(full, "/Volumes") and std.mem.countScalar(u8, full, '/') < 3) return error.WholeDrive;
    var buf: [sys.path_max]u8 = undefined;
    var buf2: [sys.path_max]u8 = undefined;
    const home = try realPath(sys.env("HOME", &buf) orelse return error.AccessDenied, &buf2);
    if (within(home, full)) return error.HomeFolder;
    if (within(full, home)) {
        // Programs keep their secrets in Library; what clouds keep there is
        // the user's.
        const rest = full[home.len..];
        if (within(rest, "/Library") and !inside(rest, "/Library/CloudStorage") and !inside(rest, "/Library/Mobile Documents")) return error.SecretFolder;
    } else {
        // The temporary folder is fine.
        const temp = inside(full, "/private/tmp") or inside(full, "/private/var/folders");
        for ([_][]const u8{ "/System", "/Library", "/Applications", "/usr", "/bin", "/sbin", "/opt", "/dev", "/cores", "/private" }) |dir|
            if (within(full, dir) and !temp) return error.SystemFolder;
    }
    var parts = std.mem.tokenizeScalar(u8, full, '/');
    while (parts.next()) |p| for (secret_folders) |s| if (std.ascii.eqlIgnoreCase(p, s)) return error.SecretFolder;
    if (st.reparse) return error.IsALink;
    if (!st.directory) return error.NotAFolder;
    if (full.len > out.len) return error.PathTooLong;
    @memcpy(out[0..full.len], full);
    return out[0..full.len];
}

fn inside(path: []const u8, parent: []const u8) bool {
    return path.len > parent.len and within(path, parent);
}

extern "c" fn realpath([*:0]const u8, *[1024]u8) ?[*:0]u8;
fn realPath(path: []const u8, out: *[sys.path_max]u8) LinkError![]const u8 {
    comptime std.debug.assert(sys.path_max == 1024); // PATH_MAX
    var z: [sys.path_max:0]u8 = undefined;
    if (path.len >= z.len) return error.PathTooLong;
    @memcpy(z[0..path.len], path);
    z[path.len] = 0;
    return std.mem.span(realpath(z[0..path.len :0], out) orelse return error.NotFound);
}

pub const Reason = enum { ignored, hidden, link, unsupported, secret, too_large, no_text, protected, damaged, unreadable, duplicate, too_deep };

pub const Skip = struct {
    reason: Reason,
    start: u32,
    end: u32,
};

pub const Report = struct {
    added: u32 = 0,
    updated: u32 = 0,
    removed: u32 = 0,
    unchanged: u32 = 0,
    skipped: [@typeInfo(Reason).@"enum".field_names.len]u32 = @splat(0),
    /// Paths of the first skipped files, for the user.
    list: []Skip = &.{},
    list_len: usize = 0,
    names: []u8 = &.{},
    names_len: usize = 0,
    /// The folder has more files than are followed.
    too_many_files: bool = false,
    /// Part of the folder could not be listed; nothing was removed.
    incomplete: bool = false,

    fn skip(r: *Report, reason: Reason, path: []const u8) void {
        r.skipped[@backingInt(reason)] += 1;
        if (r.list_len == r.list.len or path.len > r.names.len - r.names_len) return;
        @memcpy(r.names[r.names_len..][0..path.len], path);
        r.list[r.list_len] = .{ .reason = reason, .start = @intCast(r.names_len), .end = @intCast(r.names_len + path.len) };
        r.list_len += 1;
        r.names_len += path.len;
    }

    pub fn skippedFiles(r: *const Report) u32 {
        var n: u32 = 0;
        for (r.skipped) |x| n += x;
        return n;
    }
};

/// Bring the base up to date with the folder. `kb` is a pointer to a `Base`.
/// Errors are of the base itself; a file that cannot be read is a skip.
pub fn sync(kb: anytype, folder: u64, options: base.AddOptions, b: base.Buffers, report: *Report) base.Error!void {
    var root_buf: [sys.path_max]u8 = undefined;
    var root = try kb.folderPath(folder, &root_buf);
    for (kb.entries()) |*d| d.seen = false;
    var full_buf: [sys.path_max]u8 = undefined;
    root = check(root, &full_buf) catch return error.NoSuchFile;

    var walk: Walk = .{ .rules = .{} };
    @memcpy(walk.path[0..root.len], root);
    walk.len[0] = root.len;
    var files: u32 = 0;
    walk.enter(report);
    while (walk.next(report)) |f| {
        files += 1;
        if (files > max_files) {
            report.too_many_files = true;
            report.incomplete = true;
            break;
        }
        var o = options;
        o.folder = folder;
        const known = kb.entryOfPath(f.path);
        if (known) |d| d.seen = true;
        const r = kb.addFile(f.path, o, b) catch |err| {
            const reason: Reason = switch (err) {
                error.BaseFull, error.Full, error.DiskFailed, error.Cancelled, error.Busy, error.NewerFormat, error.BuffersTooSmall => return err,
                error.UnsupportedFormat, error.NotText, error.UnsupportedEncoding => .unsupported,
                error.SecretFile => .secret,
                error.TooLarge, error.TextFull, error.TooManyChunks, error.TooManyBlocks, error.TooManyPages, error.ZipTooLarge, error.TooMuchWork => .too_large,
                error.NoText, error.OnlyScans => .no_text,
                error.Encrypted, error.ZipEncrypted => .protected,
                error.NoSuchFile, error.FileUnreadable, error.NotSeen => .unreadable,
                else => .damaged,
            };
            // What the file used to say is no longer true.
            if (known) |d| if (reason != .unreadable) {
                try kb.remove(d.id);
                report.removed += 1;
            };
            report.skip(reason, f.path);
            continue;
        };
        switch (r.kind) {
            .added => report.added += 1,
            .updated => report.updated += 1,
            .unchanged => report.unchanged += 1,
            .duplicate => report.skip(.duplicate, f.path),
        }
        if (kb.entry(r.id)) |d| d.seen = true;
        if (r.text_bytes > max_text) {
            try kb.remove(r.id);
            report.skip(.too_large, f.path);
        }
    }
    walk.end();
    // Files that have gone, but only when everything was looked at.
    if (!report.incomplete) for (kb.entries()) |*d| if (d.live and d.folder == folder and !d.seen) {
        try kb.remove(d.id);
        report.removed += 1;
    };
}

const Walk = struct {
    path: [sys.path_max]u8 = undefined,
    dirs: [max_depth]sys.Dir = @splat(.{}),
    len: [max_depth + 1]usize = undefined,
    depth: usize = 0,
    rules: Rules,

    const File = struct { path: []const u8 };

    fn enter(w: *Walk, report: *Report) void {
        const here = w.path[0..w.len[w.depth]];
        w.rules.load(here, w.depth, w.len[0]);
        w.dirs[w.depth] = .{};
        w.dirs[w.depth].open(here) catch {
            report.incomplete = true;
            return;
        };
    }

    fn next(w: *Walk, report: *Report) ?File {
        while (true) {
            const at = w.len[w.depth];
            const d = &w.dirs[w.depth];
            const e = (if (d.handle == null) null else d.next() catch blk: {
                report.incomplete = true;
                break :blk null;
            }) orelse {
                d.close();
                w.rules.leave(w.depth);
                if (w.depth == 0) return null;
                w.depth -= 1;
                continue;
            };
            if (at + 1 + e.name.len > w.path.len) {
                report.skip(.unreadable, w.path[0..at]);
                continue;
            }
            w.path[at] = sys.separator;
            @memcpy(w.path[at + 1 ..][0..e.name.len], e.name);
            const full = w.path[0 .. at + 1 + e.name.len];
            const reason: ?Reason = if (e.reparse)
                .link
            else if (e.hidden or e.name[0] == '.')
                (if (extract.isSecret(e.name)) .secret else .hidden)
            else if (w.rules.ignored(full[w.len[0] + 1 ..], e.directory) or (e.directory and isBuild(e.name)))
                .ignored
            else if (e.directory and w.depth + 1 == max_depth)
                .too_deep
            else
                null;
            if (reason) |r| {
                report.skip(r, full);
                continue;
            }
            if (!e.directory) return .{ .path = full };
            w.depth += 1;
            w.len[w.depth] = full.len;
            w.enter(report);
        }
    }

    fn end(w: *Walk) void {
        for (w.dirs[0 .. w.depth + 1]) |*d| d.close();
    }
};

fn isBuild(name: []const u8) bool {
    for (skipped_folders) |s| if (std.ascii.eqlIgnoreCase(name, s)) return true;
    for (secret_folders) |s| if (std.ascii.eqlIgnoreCase(name, s)) return true;
    return false;
}

/// The .gitignore files from the linked folder down to the present one.
const Rules = struct {
    text: [64 * 1024]u8 = undefined,
    ends: [max_depth + 1]u32 = @splat(0),
    /// Length of each folder's path relative to the linked one.
    bases: [max_depth]u32 = @splat(0),
    depth: usize = 0,

    fn load(r: *Rules, dir: []const u8, depth: usize, root_len: usize) void {
        r.depth = depth + 1;
        const at = r.ends[depth];
        r.ends[depth + 1] = at;
        r.bases[depth] = @intCast((dir.len - root_len) -| 1);
        var buf: [sys.path_max]u8 = undefined;
        const p = sys.join(&buf, dir, ".gitignore") catch return;
        // Rules that do not fit are not followed: files show up, none hide.
        const text = sys.readFile(p, r.text[at..]) catch return;
        r.ends[depth + 1] = at + @as(u32, @intCast(text.len));
    }

    fn leave(r: *Rules, depth: usize) void {
        r.depth = depth;
    }

    fn ignored(r: *const Rules, path: []const u8, directory: bool) bool {
        var result = false;
        for (0..r.depth) |i| {
            const inner = std.mem.trimStart(u8, path[@min(path.len, r.bases[i])..], if (mac) "/" else "\\");
            var lines = std.mem.splitScalar(u8, r.text[r.ends[i]..r.ends[i + 1]], '\n');
            while (lines.next()) |line| if (rule(line, inner, directory)) |x| {
                result = x;
            };
        }
        return result;
    }
};

/// What one line says about a path: true ignore, false keep, null nothing.
fn rule(line_: []const u8, path: []const u8, directory: bool) ?bool {
    var line = std.mem.trimEnd(u8, line_, " \t\r");
    if (line.len == 0 or line[0] == '#') return null;
    const keep = line[0] == '!';
    if (keep) line = line[1..];
    if (line.len > 0 and line[0] == '\\') line = line[1..];
    if (std.mem.endsWith(u8, line, "/")) {
        if (!directory) return null;
        line = line[0 .. line.len - 1];
    }
    if (line.len == 0 or line.len > 512) return null;
    const anchored = std.mem.findScalar(u8, line, '/') != null;
    if (line[0] == '/') line = line[1..];
    const subject = if (anchored) path else sys.baseName(path);
    return if (glob(line, subject)) !keep else null;
}

/// `*` and `?` within a name, `**` across names. Work is bounded by the
/// product of the lengths: one place to go back to for each kind of star.
fn glob(p: []const u8, s: []const u8) bool {
    // Reachable places in the pattern, moved along the path.
    var now: [513]bool = @splat(false);
    var then: [513]bool = undefined;
    now[0] = true;
    close(p, &now);
    for (s) |raw| {
        const c = if (raw == '\\') '/' else std.ascii.toLower(raw);
        @memset(then[0 .. p.len + 1], false);
        for (0..p.len) |i| {
            if (!now[i]) continue;
            switch (p[i]) {
                '*' => {
                    const deep = (i + 1 < p.len and p[i + 1] == '*') or (i > 0 and p[i - 1] == '*');
                    if (deep or c != '/') then[i] = true;
                },
                '?' => if (c != '/') {
                    then[i + 1] = true;
                },
                '[' => {
                    const end = std.mem.findScalarPos(u8, p, @min(i + 2, p.len), ']') orelse {
                        if (c == '[') then[i + 1] = true;
                        continue;
                    };
                    var set = p[i + 1 .. end];
                    const not = set[0] == '!' or set[0] == '^';
                    if (not) set = set[1..];
                    var in = false;
                    var k: usize = 0;
                    while (k < set.len) : (k += 1) {
                        if (k + 2 < set.len and set[k + 1] == '-') {
                            if (c >= std.ascii.toLower(set[k]) and c <= std.ascii.toLower(set[k + 2])) in = true;
                            k += 2;
                        } else if (std.ascii.toLower(set[k]) == c) in = true;
                    }
                    if (in != not and c != '/') then[end + 1] = true;
                },
                '\\' => if (i + 1 < p.len and std.ascii.toLower(p[i + 1]) == c) {
                    then[i + 2] = true;
                },
                else => if (std.ascii.toLower(p[i]) == c) {
                    then[i + 1] = true;
                },
            }
        }
        @memcpy(now[0 .. p.len + 1], then[0 .. p.len + 1]);
        close(p, &now);
    }
    return now[p.len];
}

/// Stars may stand for nothing; "**/" too.
fn close(p: []const u8, at: *[513]bool) void {
    for (0..p.len) |i| if (at[i] and p[i] == '*') {
        at[i + 1] = true;
        if (i + 2 < p.len and p[i + 1] == '*' and p[i + 2] == '/') at[i + 3] = true;
    };
}

test "folders: ignore rules" {
    const testing = std.testing;
    const T = struct { []const u8, []const u8, bool, ?bool };
    for ([_]T{
        .{ "*.log", "a\\b.LOG", false, true },
        .{ "*.log", "a\\b.logs", false, null },
        .{ "/out", "out", true, true },
        .{ "/out", "x\\out", true, null },
        .{ "out/", "x\\out", true, true },
        .{ "out/", "x\\out", false, null },
        .{ "!keep.log", "keep.log", false, false },
        .{ "a/**/b", "a\\b", false, true },
        .{ "a/**/b", "a\\x\\y\\b", false, true },
        .{ "a/*/b", "a\\x\\y\\b", false, null },
        .{ "**/x?", "q\\w\\x1", false, true },
        .{ "f[0-9a].t", "f7.t", false, true },
        .{ "f[!0-9].t", "f7.t", false, null },
        .{ "\\#x", "#x", false, true },
        .{ "# note", "# note", false, null },
        .{ "doc/a", "doc\\a", false, true },
    }) |t| {
        errdefer std.debug.print("{s} {s}\n", .{ t[0], t[1] });
        var own: [32]u8 = undefined;
        for (t[1], own[0..t[1].len]) |c, *o| o.* = if (c == '\\') sys.separator else c;
        try testing.expectEqual(t[3], rule(t[0], own[0..t[1].len], t[2]));
    }
    // Many stars take no longer.
    try testing.expect(!glob("*a*a*a*a*a*a*a*a*a*a*a*a*a*a*a*b", &@as([1000]u8, @splat('a'))));
}

test "folders: which may be linked on a Mac" {
    if (!mac) return error.SkipZigTest;
    const testing = std.testing;
    var out: [sys.path_max]u8 = undefined;
    var buf: [sys.path_max]u8 = undefined;
    var b2: [sys.path_max]u8 = undefined;
    try testing.expectError(error.WholeDrive, check("/", &out));
    try testing.expectError(error.WholeDrive, check("/Volumes", &out));
    for ([_][]const u8{ "/usr/lib", "/etc", "/Applications", "/System/Library", "/private/var" }) |p| try testing.expectError(error.SystemFolder, check(p, &out));
    const home = sys.env("HOME", &buf).?;
    try testing.expectError(error.HomeFolder, check(home, &out));
    try testing.expectError(error.HomeFolder, check(sys.dirName(home), &out));
    try testing.expectError(error.SecretFolder, check(try sys.join(&b2, home, "Library/Preferences"), &out));
    try testing.expectError(error.SecretFolder, check(try sys.join(&b2, home, "library/preferences"), &out));
    // (the temporary folder itself is the system's, one in it is not)
    try testing.expectError(error.SystemFolder, check("/tmp", &out));
}

test "folders: which may be linked" {
    if (mac) return error.SkipZigTest;
    const testing = std.testing;
    var out: [sys.path_max]u8 = undefined;
    var buf: [sys.path_max]u8 = undefined;
    try testing.expectError(error.WholeDrive, check("C:\\", &out));
    try testing.expectError(error.SystemFolder, check("C:\\Windows\\System32", &out));
    const home = sys.env("USERPROFILE", &buf).?;
    try testing.expectError(error.HomeFolder, check(home, &out));
    try testing.expectError(error.HomeFolder, check(sys.dirName(home), &out));
    var b2: [sys.path_max]u8 = undefined;
    try testing.expectError(error.SecretFolder, check(try sys.join(&b2, home, ".ssh"), &out));
    try testing.expectError(error.SecretFolder, check(try sys.join(&b2, home, "AppData\\Roaming\\x"), &out));
    try testing.expectError(error.WholeDrive, check("\\\\server\\share", &out));
}
