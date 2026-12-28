//! Addresses, after the URL Standard: joining, putting in order, cutting up.
const std = @import("std");

pub const Url = struct {
    protocol: []const u8 = "",
    username: []const u8 = "",
    password: []const u8 = "",
    hostname: []const u8 = "",
    port: []const u8 = "",
    pathname: []const u8 = "",
    search: []const u8 = "",
    hash: []const u8 = "",
    /// Has "//" and a place for a host.
    slashes: bool = false,
    /// From its start to the end of the port.
    host_end: usize = 0,
    host_from: usize = 0,
};

fn special(p: []const u8) ?[]const u8 {
    inline for (.{ .{ "http:", "80" }, .{ "https:", "443" }, .{ "ws:", "80" }, .{ "wss:", "443" }, .{ "ftp:", "21" }, .{ "file:", "" } }) |x| if (std.mem.eql(u8, p, x[0])) return x[1];
    return null;
}
pub fn schemeEnd(s: []const u8) ?usize {
    if (s.len == 0 or !std.ascii.isAlphabetic(s[0])) return null;
    for (s, 0..) |c, i| {
        if (c == ':') return i + 1;
        if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '-' and c != '.') return null;
    }
    return null;
}

/// The parts of an address that `join` has made.
pub fn cut(s: []const u8) ?Url {
    const e = schemeEnd(s) orelse return null;
    var u = Url{ .protocol = s[0..e] };
    var i = e;
    const h = std.mem.indexOfScalarPos(u8, s, e, '#') orelse s.len;
    if (h + 1 < s.len) u.hash = s[h..];
    const q = std.mem.indexOfScalarPos(u8, s[0..h], e, '?') orelse h;
    if (q + 1 < h) u.search = s[q..h];
    if (std.mem.startsWith(u8, s[i..], "//")) {
        u.slashes = true;
        i += 2;
        const end = std.mem.indexOfScalarPos(u8, s[0..q], i, '/') orelse q;
        var a = s[i..end];
        if (std.mem.lastIndexOfScalar(u8, a, '@')) |k| {
            const c = std.mem.indexOfScalar(u8, a[0..k], ':') orelse k;
            u.username = a[0..c];
            u.password = if (c < k) a[c + 1 .. k] else "";
            i += k + 1;
            a = a[k + 1 ..];
        }
        u.host_from = i;
        u.host_end = end;
        const from = if (a.len > 0 and a[0] == '[') std.mem.indexOfScalar(u8, a, ']') orelse 0 else 0;
        if (std.mem.indexOfScalarPos(u8, a, from, ':')) |k| {
            u.hostname = a[0..k];
            u.port = a[k + 1 ..];
        } else u.hostname = a;
        i = end;
    }
    u.pathname = s[i..q];
    return u;
}

const Out = struct {
    b: []u8,
    n: usize = 0,
    fn put(o: *Out, s: []const u8) error{Bad}!void {
        if (o.n + s.len > o.b.len) return error.Bad;
        @memcpy(o.b[o.n..][0..s.len], s);
        o.n += s.len;
    }
    fn encoded(o: *Out, s: []const u8, unsafe: []const u8) error{Bad}!void {
        for (s) |c| {
            if (c <= 0x20 or c >= 0x7F or std.mem.indexOfScalar(u8, unsafe, c) != null) {
                const hex = "0123456789ABCDEF";
                try o.put(&.{ '%', hex[c >> 4], hex[c & 15] });
            } else try o.put(&.{c});
        }
    }
};

/// The whole address for what is written in a page; null: not an address.
/// `buf` is to hold three times both and a little.
pub fn join(buf: []u8, in: []const u8, base: []const u8) ?[]const u8 {
    if (buf.len < in.len + 8) return null;
    // Without blanks around it and line ends in it
    const tail = buf[buf.len - in.len ..];
    var n: usize = 0;
    for (std.mem.trim(u8, in, " \t\r\n\x0c\x00")) |c| if (c != '\t' and c != '\n' and c != '\r') {
        tail[n] = c;
        n += 1;
    };
    var o = Out{ .b = buf[0 .. buf.len - in.len] };
    return make(&o, tail[0..n], base) catch null;
}
fn make(o: *Out, s0: []const u8, base: []const u8) error{Bad}![]const u8 {
    var s = s0;
    const b = cut(base);
    var hash: []const u8 = "";
    if (schemeEnd(s)) |e| {
        var p: [32]u8 = undefined;
        if (e > p.len) return error.Bad;
        const proto = loweredInto(&p, s[0..e]);
        const sp = special(proto) != null;
        if (!sp and !std.mem.startsWith(u8, s[e..], "/")) {
            // data:, mailto:, about: and the like stay as they are.
            try o.put(proto);
            for (s[e..]) |c| if (c < 0x20 or c >= 0x7F) try o.encoded(&.{c}, "") else try o.put(&.{c});
            return o.b[0..o.n];
        }
        const same = sp and b != null and std.mem.eql(u8, b.?.protocol, proto) and !startsSlash(s[e..]);
        s = s[e..];
        if (!same) {
            try o.put(proto);
            if (sp) {
                while (startsSlash(s)) s = s[1..];
                try o.put("//");
                if (std.mem.eql(u8, proto, "file:")) {
                    try o.put("/");
                    s = try rest(o, s, true, &hash, o.n - 1);
                    return finish(o, s, hash);
                }
                return authority(o, s, special(proto).?, true);
            }
            if (std.mem.startsWith(u8, s, "//")) {
                try o.put("//");
                return authority(o, s[2..], "", false);
            }
            const from = o.n;
            s = try rest(o, s, false, &hash, from);
            return finish(o, s, hash);
        }
    }
    const q = b orelse return error.Bad;
    const sp = special(q.protocol) != null;
    if (!q.slashes) {
        if (s.len > 0 and s[0] == '#') {
            try o.put(noHash(base));
            try o.encoded(s, "\"<>`");
            return o.b[0..o.n];
        }
        return error.Bad;
    }
    try o.put(q.protocol);
    try o.put("//");
    if (std.mem.startsWith(u8, s, "//") or (sp and std.mem.startsWith(u8, s, "\\\\"))) return authority(o, s[2..], special(q.protocol) orelse "", sp);
    const host_from = q.protocol.len + 2;
    try o.put(base[host_from..q.host_end]);
    const from = o.n;
    if (s.len == 0 or s[0] == '#') {
        try o.put(q.pathname);
        try o.put(q.search);
        if (s.len > 1) try o.encoded(s, "\"<>`");
        return o.b[0..o.n];
    }
    if (s[0] == '?') {
        try o.put(q.pathname);
    } else if (!startsSlash(s) or (!sp and s[0] != '/')) {
        const dir = std.mem.lastIndexOfScalar(u8, q.pathname, '/') orelse 0;
        try o.put(q.pathname[0..dir]);
        try o.put("/");
    }
    s = try rest(o, s, sp, &hash, from);
    return finish(o, s, hash);
}
fn noHash(s: []const u8) []const u8 {
    return s[0 .. std.mem.indexOfScalar(u8, s, '#') orelse s.len];
}
fn startsSlash(s: []const u8) bool {
    return s.len > 0 and (s[0] == '/' or s[0] == '\\');
}
fn authority(o: *Out, s: []const u8, port: []const u8, sp: bool) error{Bad}![]const u8 {
    const end = std.mem.indexOfAny(u8, s, if (sp) "/\\?#" else "/?#") orelse s.len;
    var a = s[0..end];
    if (std.mem.lastIndexOfScalar(u8, a, '@')) |k| {
        try o.encoded(a[0..k], "\"<>`#?{}/;=@[\\]^|");
        try o.put("@");
        a = a[k + 1 ..];
    }
    if (a.len == 0 and sp) return error.Bad;
    const from = if (a.len > 0 and a[0] == '[') std.mem.indexOfScalar(u8, a, ']') orelse return error.Bad else 0;
    const colon = std.mem.indexOfScalarPos(u8, a, from, ':') orelse a.len;
    var i: usize = 0;
    while (i < colon) : (i += 1) {
        var c = a[i];
        if (c == '%' and i + 2 < colon) {
            c = std.fmt.parseInt(u8, a[i + 1 ..][0..2], 16) catch return error.Bad;
            i += 2;
        }
        if (from == 0 and (c <= 0x20 or std.mem.indexOfScalar(u8, "#/:<>?@[\\]^|%", c) != null)) return error.Bad;
        try o.put(&.{std.ascii.toLower(c)});
    }
    if (colon + 1 < a.len) {
        const x = std.fmt.parseInt(u16, a[colon + 1 ..], 10) catch return error.Bad;
        var t: [8]u8 = undefined;
        const num = std.fmt.bufPrint(&t, "{d}", .{x}) catch unreachable;
        if (!std.mem.eql(u8, num, port)) {
            try o.put(":");
            try o.put(num);
        }
    }
    const path = o.n;
    var hash: []const u8 = "";
    if (sp and !startsSlash(s[end..])) try o.put("/");
    const q = try rest(o, s[end..], sp, &hash, path);
    return finish(o, q, hash);
}
/// Path pieces, with . and .. worked off; gives back the query.
fn rest(o: *Out, s0: []const u8, sp: bool, hash: *[]const u8, floor: usize) error{Bad}![]const u8 {
    var s = s0;
    if (std.mem.indexOfScalar(u8, s, '#')) |k| {
        hash.* = s[k..];
        s = s[0..k];
    }
    var query: []const u8 = "";
    if (std.mem.indexOfScalar(u8, s, '?')) |k| {
        query = s[k..];
        s = s[0..k];
    }
    while (s.len > 0) {
        if (startsSlash(s) and (sp or s[0] == '/')) {
            if (o.n == floor or o.b[o.n - 1] != '/' or s0.ptr != s.ptr) try o.put("/");
            s = s[1..];
            continue;
        }
        const e = std.mem.indexOfAny(u8, s, if (sp) "/\\" else "/") orelse s.len;
        const p = s[0..e];
        s = s[e..];
        const one = std.mem.eql(u8, p, ".") or std.ascii.eqlIgnoreCase(p, "%2e");
        const two = std.mem.eql(u8, p, "..") or std.ascii.eqlIgnoreCase(p, "%2e%2e") or std.ascii.eqlIgnoreCase(p, ".%2e") or std.ascii.eqlIgnoreCase(p, "%2e.");
        if (one or two) {
            if (two and o.n > floor) {
                o.n -= 1;
                while (o.n > floor and o.b[o.n - 1] != '/') o.n -= 1;
                if (o.n == floor) try o.put("/");
            }
            if (s.len > 0) s = s[1..];
            continue;
        }
        try o.encoded(p, "\"<>`{}");
    }
    return query;
}
fn finish(o: *Out, query: []const u8, hash: []const u8) error{Bad}![]const u8 {
    if (query.len > 0) try o.encoded(query, "\"<>'");
    if (hash.len > 0) try o.encoded(hash, "\"<>`");
    return o.b[0..o.n];
}

test "addresses" {
    var b: [600]u8 = undefined;
    const base = "https://a.org/x/y/z.html?q=1#h";
    const list = [_][2][]const u8{
        .{ "b.png", "https://a.org/x/y/b.png" },           .{ "../b", "https://a.org/x/b" },                   .{ "/b/./c/../d", "https://a.org/b/d" },
        .{ "?k=2", "https://a.org/x/y/z.html?k=2" },       .{ "#t", "https://a.org/x/y/z.html?q=1#t" },        .{ "//C.com:443", "https://c.com/" },
        .{ "HTTP://E.com:80/a b", "http://e.com/a%20b" },  .{ "data:text/plain,a b", "data:text/plain,a b" },   .{ "", "https://a.org/x/y/z.html?q=1" },
        .{ "../../../../k", "https://a.org/k" },           .{ "mailto:x@y", "mailto:x@y" },                    .{ "http://u:p@h:8080/?a#b", "http://u:p@h:8080/?a#b" },
        .{ ".", "https://a.org/x/y/" },                    .{ "a//b/", "https://a.org/x/y/a//b/" },             .{ "file:///C:/a/../b", "file:///C:/b" },
    };
    for (list) |x| try std.testing.expectEqualStrings(x[1], join(&b, x[0], base) orelse "null");
    const u = cut("https://u:p@h.x:81/a/b?c=d#e").?;
    try std.testing.expectEqualStrings("h.x", u.hostname);
    try std.testing.expectEqualStrings("81", u.port);
    try std.testing.expectEqualStrings("/a/b", u.pathname);
    try std.testing.expect(join(&b, "x", "about:blank") == null);
}

fn loweredInto(to: []u8, text: []const u8) []u8 {
    for (to[0..text.len], text) |*c, x| c.* = std.ascii.toLower(x);
    return to[0..text.len];
}
