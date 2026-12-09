//! MSIX / AppX package manifests (AppxManifest.xml), read without an
//! allocator: a package's identity (its full and family names, as Windows
//! derives them), the packages it depends on, its applications, and the
//! WinRT classes it serves in-process (`windows.activatableClass.
//! inProcessServer`), so a Windows host can give a packaged program its
//! identity, its package graph and RoGetActivationFactory.
//!
//! Every string handed out is a slice of the manifest text the caller
//! keeps; the tables are fixed-size and say when they are full.

const std = @import("std");

pub const MAX_DEPS = 16;
pub const MAX_APPS = 8;

pub const Identity = struct {
    name: []const u8 = "",
    publisher: []const u8 = "",
    version: []const u8 = "",
    arch: []const u8 = "",
    resource_id: []const u8 = "",
};

pub const Dependency = struct {
    name: []const u8,
    min_version: []const u8,
};

pub const Application = struct {
    id: []const u8,
    executable: []const u8,
    entry_point: []const u8,
};

pub const Threading = enum { both, sta, mta };

pub const Class = struct {
    id: []const u8,
    /// The DLL serving it, relative to the package's folder.
    path: []const u8,
    threading: Threading,
};

pub const Manifest = struct {
    identity: Identity = .{},
    deps: [MAX_DEPS]Dependency = undefined,
    dep_n: u8 = 0,
    apps: [MAX_APPS]Application = undefined,
    app_n: u8 = 0,
    framework: bool = false,
    /// Classes found but not kept (the caller's table was full).
    classes_dropped: u32 = 0,
    class_n: u32 = 0,

    pub fn dependencies(m: *const Manifest) []const Dependency {
        return m.deps[0..m.dep_n];
    }
    pub fn applications(m: *const Manifest) []const Application {
        return m.apps[0..m.app_n];
    }
};

pub const Error = error{ NotAManifest, NoIdentity };

/// Read `text` (the manifest, UTF-8); its in-process classes go to
/// `classes` (as many as fit; `m.class_n` of them, `m.classes_dropped`
/// more not kept).
pub fn parse(text: []const u8, m: *Manifest, classes: []Class) Error!void {
    m.* = .{};
    var it = Tags{ .s = text };
    var in_deps = false;
    var in_server = false;
    var in_path = false;
    var path: []const u8 = "";
    var saw_package = false;
    while (it.next()) |t| {
        if (t.closing) {
            if (eqlTag(t.name, "Dependencies")) in_deps = false;
            if (eqlTag(t.name, "InProcessServer")) in_server = false;
            if (eqlTag(t.name, "Path")) in_path = false;
            continue;
        }
        if (in_path and t.text_before.len > 0) {}
        if (eqlTag(t.name, "Package")) {
            saw_package = true;
        } else if (eqlTag(t.name, "Identity") and m.identity.name.len == 0) {
            m.identity = .{
                .name = t.attr("Name") orelse "",
                .publisher = t.attr("Publisher") orelse "",
                .version = t.attr("Version") orelse "",
                .arch = t.attr("ProcessorArchitecture") orelse "neutral",
                .resource_id = t.attr("ResourceId") orelse "",
            };
        } else if (eqlTag(t.name, "Framework")) {
            m.framework = std.mem.eql(u8, std.mem.trim(u8, it.textAfter(), " \t\r\n"), "true");
        } else if (eqlTag(t.name, "Dependencies")) {
            in_deps = !t.self_closing;
        } else if (eqlTag(t.name, "PackageDependency") and in_deps) {
            if (m.dep_n < MAX_DEPS) {
                m.deps[m.dep_n] = .{ .name = t.attr("Name") orelse "", .min_version = t.attr("MinVersion") orelse "0.0.0.0" };
                m.dep_n += 1;
            }
        } else if (eqlTag(t.name, "Application")) {
            if (m.app_n < MAX_APPS) {
                m.apps[m.app_n] = .{
                    .id = t.attr("Id") orelse "",
                    .executable = t.attr("Executable") orelse "",
                    .entry_point = t.attr("EntryPoint") orelse "",
                };
                m.app_n += 1;
            }
        } else if (eqlTag(t.name, "InProcessServer")) {
            in_server = !t.self_closing;
            path = "";
        } else if (eqlTag(t.name, "Path") and in_server) {
            in_path = true;
            path = std.mem.trim(u8, it.textAfter(), " \t\r\n");
        } else if (eqlTag(t.name, "ActivatableClass") and in_server) {
            const id = t.attr("ActivatableClassId") orelse continue;
            if (m.class_n < classes.len) {
                classes[m.class_n] = .{ .id = id, .path = path, .threading = threadingOf(t.attr("ThreadingModel") orelse "both") };
                m.class_n += 1;
            } else m.classes_dropped += 1;
        }
    }
    if (!saw_package) return error.NotAManifest;
    if (m.identity.name.len == 0 or m.identity.publisher.len == 0) return error.NoIdentity;
}

fn threadingOf(s: []const u8) Threading {
    if (std.ascii.eqlIgnoreCase(s, "sta")) return .sta;
    if (std.ascii.eqlIgnoreCase(s, "mta")) return .mta;
    return .both;
}

/// Compare a tag's name without its namespace prefix ("uap:Extension").
fn eqlTag(name: []const u8, want: []const u8) bool {
    const local = if (std.mem.lastIndexOfScalar(u8, name, ':')) |i| name[i + 1 ..] else name;
    return std.mem.eql(u8, local, want);
}

const Tag = struct {
    name: []const u8,
    attrs: []const u8,
    closing: bool,
    self_closing: bool,
    text_before: []const u8 = "",

    /// An attribute's value (no entity decoding: identities and class
    /// names have none).
    fn attr(t: Tag, key: []const u8) ?[]const u8 {
        var i: usize = 0;
        const a = t.attrs;
        while (i < a.len) {
            while (i < a.len and isSpace(a[i])) i += 1;
            const k0 = i;
            while (i < a.len and a[i] != '=' and !isSpace(a[i])) i += 1;
            const k = a[k0..i];
            while (i < a.len and isSpace(a[i])) i += 1;
            if (i >= a.len or a[i] != '=') {
                i += 1;
                continue;
            }
            i += 1;
            while (i < a.len and isSpace(a[i])) i += 1;
            if (i >= a.len) break;
            const q = a[i];
            if (q != '"' and q != '\'') break;
            i += 1;
            const v0 = i;
            while (i < a.len and a[i] != q) i += 1;
            const v = a[v0..@min(i, a.len)];
            i += 1;
            if (eqlTag(k, key)) return v;
        }
        return null;
    }
};

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

/// The start and end tags of an XML text, in order (comments, the
/// declaration and processing instructions skipped).
const Tags = struct {
    s: []const u8,
    i: usize = 0,

    fn next(t: *Tags) ?Tag {
        while (true) {
            const lt = std.mem.indexOfScalarPos(u8, t.s, t.i, '<') orelse return null;
            if (std.mem.startsWith(u8, t.s[lt..], "<!--")) {
                const e = std.mem.indexOfPos(u8, t.s, lt + 4, "-->") orelse return null;
                t.i = e + 3;
                continue;
            }
            if (lt + 1 < t.s.len and (t.s[lt + 1] == '?' or t.s[lt + 1] == '!')) {
                const e = std.mem.indexOfScalarPos(u8, t.s, lt, '>') orelse return null;
                t.i = e + 1;
                continue;
            }
            // (no '>' inside quoted values in these manifests' tags)
            var e = lt + 1;
            var q: u8 = 0;
            while (e < t.s.len) : (e += 1) {
                const c = t.s[e];
                if (q != 0) {
                    if (c == q) q = 0;
                } else if (c == '"' or c == '\'') q = c else if (c == '>') break;
            }
            if (e >= t.s.len) return null;
            t.i = e + 1;
            var body = t.s[lt + 1 .. e];
            const closing = body.len > 0 and body[0] == '/';
            if (closing) body = body[1..];
            const self_closing = body.len > 0 and body[body.len - 1] == '/';
            if (self_closing) body = body[0 .. body.len - 1];
            var n: usize = 0;
            while (n < body.len and !isSpace(body[n])) n += 1;
            return .{ .name = body[0..n], .attrs = body[n..], .closing = closing, .self_closing = self_closing };
        }
    }

    /// The text from the last tag to the next '<'.
    fn textAfter(t: *const Tags) []const u8 {
        const e = std.mem.indexOfScalarPos(u8, t.s, t.i, '<') orelse t.s.len;
        return t.s[t.i..e];
    }
};

// ── Package names ───────────────────────────────────────────────────────────

/// The publisher ID in package names ("8wekyb3d8bbwe" for Microsoft): the
/// first 8 bytes of the SHA-256 of the publisher (UTF-16LE), as 13
/// base-32 digits (Crockford's alphabet, lower case; 65 bits, the last
/// one a zero).
pub fn publisherId(publisher: []const u8, out: *[13]u8) void {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    for (publisher) |c| h.update(&.{ c, 0 }); // (publishers are ASCII)
    var d: [32]u8 = undefined;
    h.final(&d);
    const v = std.mem.readInt(u64, d[0..8], .big);
    const alphabet = "0123456789abcdefghjkmnpqrstvwxyz";
    for (0..13) |i| {
        const shift: i32 = 59 - 5 * @as(i32, @intCast(i));
        const bits: u64 = if (shift >= 0) v >> @intCast(shift) else v << @intCast(-shift);
        out[i] = alphabet[@intCast(bits & 31)];
    }
}

/// "Name_Version_Arch_ResourceId_PublisherId".
pub fn fullName(id: Identity, out: []u8) ?[]const u8 {
    var p: [13]u8 = undefined;
    publisherId(id.publisher, &p);
    return std.fmt.bufPrint(out, "{s}_{s}_{s}_{s}_{s}", .{ id.name, id.version, id.arch, id.resource_id, &p }) catch null;
}

/// "Name_PublisherId".
pub fn familyName(id: Identity, out: []u8) ?[]const u8 {
    var p: [13]u8 = undefined;
    publisherId(id.publisher, &p);
    return std.fmt.bufPrint(out, "{s}_{s}", .{ id.name, &p }) catch null;
}

/// A package full name's parts ("Name_Version_Arch_ResourceId_PublisherId";
/// the name may hold no '_', the resource ID may be empty).
pub const FullName = struct {
    name: []const u8,
    version: []const u8,
    arch: []const u8,
    resource_id: []const u8,
    publisher_id: []const u8,
};

pub fn parseFullName(full: []const u8) ?FullName {
    var parts: [5][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, full, '_');
    while (it.next()) |p| {
        if (n == 5) return null;
        parts[n] = p;
        n += 1;
    }
    if (n != 5 or parts[0].len == 0 or parts[1].len == 0 or parts[2].len == 0 or parts[4].len != 13) return null;
    return .{ .name = parts[0], .version = parts[1], .arch = parts[2], .resource_id = parts[3], .publisher_id = parts[4] };
}

/// A dotted version ("2.2647.101.0") as one number to compare (four
/// 16-bit parts, as PACKAGE_VERSION).
pub fn versionNumber(v: []const u8) u64 {
    var r: u64 = 0;
    var parts: u8 = 0;
    var it = std.mem.splitScalar(u8, v, '.');
    while (it.next()) |p| : (parts += 1) {
        if (parts == 4) break;
        const n = std.fmt.parseInt(u16, p, 10) catch 0;
        r |= @as(u64, n) << @intCast(48 - 16 * @as(u6, @intCast(parts)));
    }
    return r;
}

test {
    _ = @import("appx_test.sig");
}
