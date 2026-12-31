//! @zpm/cxx: C++20 modules, for the parser and what comes behind it. pp_modules.sig has put the text of
//! every imported module between the tokens, once; the marks around it say which unit a token belongs to.
//!
//! All declarations of a name are in one chain of its scope, whoever made them. Two questions are asked
//! of them, and both are always answered with yes where there are no modules:
//!   - `visible`: whether the name is seen from the text that is being read. A template sees what its own
//!     module sees, since its tokens are there.
//!   - `next`: whether another declaration of the name can be the same thing (it is attached to the same
//!     module), seen or not.
//!
//! Every declaration in a namespace gets a `Record`: the tokens, and the units that have it. A header
//! that two units have in their global parts comes twice; the second time the same tokens in the same
//! namespace are no new declaration, but one more unit for the record.
//!
//! What another unit defines is read (constants, inline functions and templates need it), but no code is
//! made for it here (`elsewhere`), unless every file has its own copy.

const std = @import("std");
const base = @import("base.sig");
const pp = @import("pp.sig");
const pp_modules = @import("pp_modules.sig");
const unit_ = @import("unit.sig");
const parser = @import("parser.sig");
const decls = @import("decl.sig");

const none = base.none;
const Error = base.Error;
const Sym = base.Sym;
const List = base.List;
const Unit = unit_.Unit;
const Parser = parser.Parser;
const eql = std.mem.eql;

const Part = enum { global, purview, private };

/// The tokens from `start` on, up to the next one.
const Region = struct {
    start: u32,
    unit: u32,
    part: Part,
    /// Inside of `extern "C"` or `extern "C++"`: attached to no module.
    apart: bool = false,
};

/// How a unit shows what it declares.
const How = enum {
    /// To nobody else: the global part, and the private one.
    own,
    /// To the units of the same module.
    module,
    exported,
};
const Sight = struct { unit: u32, how: How, next: u32 };

const Record = struct {
    start: u32,
    /// 0 while it is read, or when something was wrong.
    end: u32 = 0,
    scope: u32,
    c_linkage: bool,
    /// Not of a module: others can have the same.
    shared: bool,
    sights: u32 = none,
    next: u32 = none,
};

/// A record that declares it; there can be several, with other tokens.
const Ref = struct { record: u32, next: u32 };

/// Of a declaration.
const Origin = struct {
    /// The name of the module it is attached to, or none.
    attach: Sym = none,
    refs: u32 = none,
    /// The record that defines it.
    defined: u32 = none,
};

/// `#pragma sig export`: a module of the library shows what its headers declare.
const Library = enum { no, std, all };

/// Bits of `State.sees`.
const sees_exported: u8 = 1;
const sees_module: u8 = 2;

pub const State = struct {
    units: []const pp_modules.Unit,
    imports: []const pp_modules.Import,
    regions: List(Region),
    /// Where the parser is, and the region of that.
    at: *const u32,
    last: u32 = 0,
    records: List(Record),
    /// By the first tokens: `Record.next` goes on.
    table: []u32,
    sights: List(Sight),
    refs: List(Ref),
    origins: List(Origin),
    /// What unit `a` sees of unit `b`: at `a * units.len + b`.
    sees: []u8,
    /// Units whose code is made here: the file itself, and the headers it imports.
    owned: []bool,
    library: []Library,
    /// The record that is being read, or none.
    now: u32 = none,
    /// Headers come in the same order again: the one after the last that was found.
    guess: u32 = 0,
    exporting: bool = false,

    fn here(m: *State) Region {
        const pos = m.at.*;
        const rs = m.regions.slice();
        const i = m.last;
        if (rs[i].start <= pos and (i + 1 == rs.len or pos < rs[i + 1].start)) return rs[i];
        var low: usize = 0;
        var high = rs.len;
        // The last one that begins at `pos` or in front of it. The first begins at 0.
        while (high - low > 1) {
            const mid = low + (high - low) / 2;
            if (rs[mid].start <= pos) low = mid else high = mid;
        }
        m.last = @intCast(low);
        return rs[low];
    }
    /// What is declared now is attached to.
    fn attachNow(m: *State) Sym {
        const r = m.here();
        if (r.apart or r.part == .global) return none;
        return m.units[r.unit].name;
    }
    fn howNow(m: *State) How {
        const r = m.here();
        const x = &m.units[r.unit];
        if (x.kind == .header) return .exported;
        if (r.part != .purview) return .own;
        return if (m.exporting) .exported else .module;
    }

    fn isSeen(m: *const State, u: *const Unit, d: u32, from: u32) bool {
        const x = u.decl(d);
        if (x.kind == .namespace) return true;
        var r = m.refsOf(d);
        if (r == none) return true;
        while (r != none) : (r = m.refs.at(r).next) {
            var s = m.records.at(m.refs.at(r).record).sights;
            while (s != none) : (s = m.sights.at(s).next) {
                const y = m.sights.at(s).*;
                if (y.unit == from) return true;
                const how = m.sees[from * m.units.len + y.unit];
                if (how == 0) continue;
                switch (y.how) {
                    .exported => return true,
                    .module => if (how & sees_module != 0 and !x.flags.internal) return true,
                    .own => switch (m.library[y.unit]) {
                        .no => {},
                        .std => if (isOfStd(u, d)) return true,
                        .all => return true,
                    },
                }
            }
        }
        return false;
    }
    fn refsOf(m: *const State, d: u32) u32 {
        return if (d < m.origins.len) m.origins.at(d).refs else none;
    }

    /// Whether what is declared now with the name of `d` could be `d` again.
    fn isSame(m: *State, u: *const Unit, d: u32) bool {
        const x = u.decl(d);
        if (x.kind == .namespace or !isOfSpace(u, x) or m.refsOf(d) == none) return true;
        // Without linkage every file has its own.
        const apart = x.flags.internal or switch (x.kind) {
            .alias, .using_shadow, .namespace_alias, .enumerator => true,
            else => false,
        };
        if (apart) return m.isSeen(u, d, m.here().unit);
        return isShared(u, x) or m.origins.at(d).attach == m.attachNow();
    }

    fn isRecordOwned(m: *const State, r: u32) bool {
        var s = m.records.at(r).sights;
        while (s != none) : (s = m.sights.at(s).next) if (m.owned[m.sights.at(s).unit]) return true;
        return false;
    }

    /// Unit `n` has record `r`.
    fn see(m: *State, r: u32, n: u32, how: How) Error!void {
        const x = m.records.at(r);
        x.sights = try m.sights.add(.{ .unit = n, .how = how, .next = x.sights });
    }
    fn hasSeen(m: *const State, r: u32, n: u32) bool {
        var s = m.records.at(r).sights;
        while (s != none) : (s = m.sights.at(s).next) if (m.sights.at(s).unit == n) return true;
        return false;
    }

    /// Whether record `r` has the tokens that come now.
    fn isAgain(m: *const State, p: *const Parser, r: u32, from: u32) bool {
        const x = m.records.at(r);
        if (!x.shared or x.end == 0 or x.scope != p.scope or x.c_linkage != p.c_linkage or m.hasSeen(r, from)) return false;
        const n = x.end - x.start;
        const ts = p.u.tokens;
        if (n > ts.len - p.pos) return false;
        for (ts[x.start..x.end], ts[p.pos..][0..n]) |a, b| if (a.kind != b.kind or a.sym != b.sym) return false;
        return true;
    }
    fn slot(m: *const State, p: *const Parser) *u32 {
        var h: u32 = p.scope *% 0x9e3779b1;
        // Only what every declaration with these first tokens has too.
        for (p.u.tokens[p.pos..], 0..) |t, i| {
            h = (h ^ t.sym ^ (@as(u32, @backingInt(t.kind)) << 20)) *% 0x85ebca6b;
            if (i == 7 or t.kind == .semi or t.kind == .l_brace) break;
        }
        return &m.table[(h ^ (h >> 15)) & @as(u32, @intCast(m.table.len - 1))];
    }
    fn find(m: *State, p: *const Parser, from: u32) ?u32 {
        if (m.guess < m.records.len and m.isAgain(p, m.guess, from)) return m.guess;
        var r = m.slot(p).*;
        while (r != none) : (r = m.records.at(r).next) if (m.isAgain(p, r, from)) return r;
        return null;
    }

    /// The file itself is what others import.
    pub fn isInterface(m: *const State) bool {
        return m.units[0].isInterface();
    }
    pub fn own(m: *const State) *const pp_modules.Unit {
        return &m.units[0];
    }
    /// The modules whose initializers this file calls: `i` begins with 0.
    pub fn nextImport(m: *const State, i: *u32) ?*const pp_modules.Unit {
        while (i.* < m.imports.len) {
            const k = i.*;
            i.* += 1;
            if (!m.isCalled(k)) continue;
            const x = m.imports[k].what;
            for (0..k) |j| {
                if (m.imports[j].what == x and m.isCalled(@intCast(j))) break;
            } else return &m.units[x];
        }
        return null;
    }
    fn isCalled(m: *const State, i: u32) bool {
        const x = &m.imports[i];
        return x.what != none and m.owned[x.by] and m.units[x.what].kind == .named and m.library[x.what] == .no;
    }
    /// Whether the file has an initializer though nothing in it may need one.
    pub fn starts(m: *const State) bool {
        var i: u32 = 0;
        return m.isInterface() or m.nextImport(&i) != null;
    }
};

fn isOfSpace(u: *const Unit, x: *const unit_.Decl) bool {
    if (x.scope == none) return false;
    const k = u.scope(x.scope).kind;
    return k == .global or k == .namespace;
}

/// What std exports, [std.modules]: its namespace, and the global operators.
fn isOfStd(u: *const Unit, d: u32) bool {
    var s = u.decl(d).scope;
    if (s == Unit.global) return std.mem.startsWith(u8, u.text(u.decl(d).name), "operator ");
    while (s != none) : (s = u.scope(s).parent) if (s == u.std_scope) return true;
    return false;
}

/// Belongs to no module wherever it stands: what C knows too, `main`, and the operators of memory.
fn isShared(u: *const Unit, x: *const unit_.Decl) bool {
    if (x.flags.c_linkage) return true;
    if (x.kind != .function or x.scope != Unit.global or x.name == none) return false;
    if (x.name == u.known.main) return true;
    const s = u.text(x.name);
    return std.mem.startsWith(u8, s, "operator new") or std.mem.startsWith(u8, s, "operator delete");
}

// ---- before the parser ----

/// Reads the marks. `p` has to stay where it is. Without modules in the file nothing is kept.
pub fn begin(a: *base.Arena, p: *Parser, pre: *const pp_modules.State) Error!void {
    const u = p.u;
    const units = pre.units.slice();
    if (units.len == 1 and !units[0].own) return;
    const s = &(try a.take(State, 1))[0];
    const n = units.len;
    const most = u.decls.items.len;
    var size: usize = 1024;
    while (size < most / 4) size *= 2;
    s.* = .{
        .units = units,
        .imports = pre.imports.slice(),
        .regions = try .init(a, count(u.tokens)),
        .at = &p.pos,
        .records = try .init(a, most / 2),
        .table = try a.fill(u32, size, none),
        .sights = try .init(a, most),
        .refs = try .init(a, most),
        .origins = try .init(a, most),
        .sees = try a.fill(u8, n * n, 0),
        .owned = try a.fill(bool, n, false),
        .library = try a.fill(Library, n, .no),
    };
    try divide(u, s);
    // The imports of every unit, one behind the other.
    const first = try a.fill(u32, n, none);
    const next_ = try a.fill(u32, s.imports.len, none);
    var i = s.imports.len;
    while (i > 0) {
        i -= 1;
        const by = s.imports[i].by;
        next_[i] = first[by];
        first[by] = @intCast(i);
    }
    const g: Graph = .{ .m = s, .first = first, .next = next_ };
    for (0..n) |k| try g.reach(@intCast(k), @intCast(k), 0);
    g.own(0);
    u.mods = s;
}

/// Regions at most.
fn count(ts: []const pp.Token) usize {
    var n: usize = 1;
    for (ts) |t| switch (t.kind) {
        .pragma => n += 1,
        .kw_extern => n += 2,
        else => {},
    };
    return n;
}
/// Behind the declaration or the block that begins with token `from`.
fn endOf(ts: []const pp.Token, from: usize) usize {
    var depth: u32 = 0;
    for (ts[from..], from..) |t, k| switch (t.kind) {
        .l_brace => depth += 1,
        .r_brace => {
            if (depth <= 1) return k + 1;
            depth -= 1;
        },
        .semi => if (depth == 0) return k + 1,
        else => {},
    };
    return ts.len;
}

fn divide(u: *const Unit, m: *State) Error!void {
    var until: usize = 0;
    var stack: [256]Region = undefined;
    var depth: u32 = 0;
    var now: Region = .{ .start = 0, .unit = 0, .part = .global };
    _ = try m.regions.add(now);
    for (u.tokens, 0..) |t, k| {
        if (now.apart and k == until) {
            now.apart = false;
            now.start = @intCast(k);
            _ = try m.regions.add(now);
        }
        if (t.kind == .kw_extern and now.part != .global and !now.apart and k + 2 < u.tokens.len and u.tokens[k + 1].kind == .string_lit) {
            until = endOf(u.tokens, k + 2);
            now.apart = true;
            now.start = @intCast(k);
            _ = try m.regions.add(now);
        }
        if (t.kind != .pragma) continue;
        const rest = std.mem.cutPrefix(u8, u.text(t.sym), pp_modules.mark_prefix) orelse continue;
        var it = std.mem.tokenizeScalar(u8, rest, ' ');
        const what = std.meta.stringToEnum(pp_modules.Mark, it.next() orelse continue) orelse continue;
        now.start = @intCast(k);
        switch (what) {
            .enter => {
                if (depth == stack.len) return error.NoSpace;
                stack[depth] = now;
                depth += 1;
                now.unit = std.fmt.parseInt(u32, it.next() orelse continue, 10) catch continue;
                if (now.unit >= m.units.len) return error.Invalid;
                now.part = .global;
            },
            .end => {
                if (depth == 0) return error.Invalid;
                depth -= 1;
                now = stack[depth];
                now.start = @intCast(k);
            },
            .global => now.part = .global,
            .purview => now.part = .purview,
            .private => now.part = .private,
            .@"export" => {
                m.library[now.unit] = if (eql(u8, it.next() orelse "", "all")) .all else .std;
                continue;
            },
        }
        _ = try m.regions.add(now);
    }
}

const Graph = struct {
    m: *State,
    first: []const u32,
    next: []const u32,

    fn isSameModule(g: *const Graph, a: u32, b: u32) bool {
        const x = &g.m.units[a];
        const y = &g.m.units[b];
        return x.own and y.own and x.name == y.name;
    }
    /// What `from` sees through unit `x`, [module.import].
    fn reach(g: *const Graph, from: u32, x: u32, depth: u32) Error!void {
        if (depth > pp_modules.max_units) return error.NoSpace;
        const row = g.m.sees[from * g.m.units.len ..][0..g.m.units.len];
        var i = g.first[x];
        while (i != none) : (i = g.next[i]) {
            const k = &g.m.imports[i];
            if (k.what == none or k.what == from) continue;
            // Of its own module it gets what that imports; from others what they export. A header has
            // only imports that it passes on.
            if (x != from and !k.exported and g.m.units[x].kind != .header and !g.isSameModule(from, x)) continue;
            if (row[k.what] != 0) continue;
            row[k.what] = if (g.isSameModule(from, k.what)) sees_exported | sees_module else sees_exported;
            try g.reach(from, k.what, depth + 1);
        }
    }
    fn own(g: *const Graph, x: u32) void {
        if (g.m.owned[x]) return;
        g.m.owned[x] = true;
        var i = g.first[x];
        while (i != none) : (i = g.next[i]) {
            const w = g.m.imports[i].what;
            if (w != none and g.m.units[w].kind == .header) g.own(w);
        }
    }
};

// ---- while it is read ----

/// Whether `declaration` has to be asked for what comes now.
pub fn wants(p: *const Parser, m: *const State) bool {
    if (m.now != none) return false;
    const k = p.u.scope(p.scope).kind;
    return k == .global or k == .namespace;
}

/// A declaration of a namespace.
pub fn declaration(p: *Parser, m: *State) Error!void {
    const u = p.u;
    switch (p.kind()) {
        .kw_export => return exported(p, m),
        .semi, .pragma => return decls.plain(p),
        // Those in it are asked for one by one; `namespace a = b;` is one.
        .kw_namespace => if (p.peek(1) != .ident or p.peek(2) != .equal) return decls.plain(p),
        .kw_inline => if (p.peek(1) == .kw_namespace) return decls.plain(p),
        .kw_extern => if (p.peek(1) == .string_lit and p.peek(2) == .l_brace) return decls.plain(p),
        else => {},
    }
    const unit = m.here().unit;
    const how = m.howNow();
    const shared = m.attachNow() == none and p.kind() != .kw_asm and !(p.kind() == .kw_using and p.peek(1) == .kw_namespace);
    if (shared) if (m.find(p, unit)) |r| {
        try m.see(r, unit, how);
        m.guess = r + 1;
        const x = m.records.at(r);
        p.pos = @min(p.pos + (x.end - x.start), @as(u32, @intCast(u.tokens.len - 1)));
        return;
    };
    const place = m.slot(p);
    const r = try m.records.add(.{ .start = p.pos, .scope = p.scope, .c_linkage = p.c_linkage, .shared = shared });
    try m.see(r, unit, how);
    m.now = r;
    defer m.now = none;
    const first = u.decls.len;
    const text = u.last_asm;
    const scope = p.scope;
    try decls.plain(p);
    // The assembler's text of other units is in their files.
    if (!m.owned[unit] and u.last_asm != text) {
        u.last_asm = text;
        if (text == none) u.first_asm = none else u.tree(text).c = none;
    }
    const x = m.records.at(r);
    x.end = p.pos;
    if (shared) {
        x.next = place.*;
        place.* = r;
    }
    if (!m.exporting) return;
    for (first..u.decls.len) |k| {
        const d = u.decl(@intCast(k));
        if (d.scope != scope or d.name == none or d.from != none or !d.flags.internal) continue;
        if (d.kind == .function or d.kind == .variable) return p.failAt(d.loc, "'{s}' cannot be exported: only this file sees it", d.name);
    }
}

fn exported(p: *Parser, m: *State) Error!void {
    const r = m.here();
    if (r.part != .purview or !m.units[r.unit].interface) return p.fail("'export' stands in the interface of a module only");
    if (m.exporting) return p.fail("this is exported already");
    const space = p.u.decl(p.u.scope(p.scope).decl);
    if (space.flags.internal) return p.fail("what is in an unnamed namespace cannot be exported");
    p.next();
    m.exporting = true;
    defer m.exporting = false;
    if (!p.at(.l_brace)) return decls.declaration(p);
    p.next();
    while (!p.at(.r_brace)) {
        if (p.at(.eof)) return p.fail("'}' is missing");
        try decls.declaration(p);
    }
    p.next();
}

/// `d` is new.
pub fn added(u: *const Unit, d: u32) Error!void {
    const m = u.mods orelse return;
    const x = u.decl(d);
    // Members, parameters and the like are found through what they are in.
    if (!isOfSpace(u, x)) return;
    while (m.origins.len <= d) _ = try m.origins.add(.{});
    m.origins.at(d).* = .{
        .attach = if (x.kind == .namespace or isShared(u, x)) none else m.attachNow(),
        .refs = if (m.now == none) none else try m.refs.add(.{ .record = m.now, .next = none }),
    };
}

/// `d` is declared once more.
pub fn again(u: *const Unit, d: u32) Error!void {
    const m = u.mods orelse return;
    if (m.now == none or d >= m.origins.len or !isOfSpace(u, u.decl(d))) return;
    const o = m.origins.at(d);
    // What everybody sees stays as it is.
    if (o.refs == none) return;
    var r = o.refs;
    while (r != none) : (r = m.refs.at(r).next) if (m.refs.at(r).record == m.now) return;
    o.refs = try m.refs.add(.{ .record = m.now, .next = o.refs });
}

/// The body or value of `d` is what comes now.
pub fn defines(u: *const Unit, d: u32) Error!void {
    const m = u.mods orelse return;
    if (m.now == none) return;
    while (m.origins.len <= d) _ = try m.origins.add(.{});
    m.origins.at(d).defined = m.now;
}

pub fn visible(u: *const Unit, d: u32) bool {
    const m = u.mods orelse return true;
    return m.isSeen(u, d, m.here().unit);
}

/// `d`, or the next one behind it that a declaration with this name could mean.
pub fn next(u: *const Unit, d: u32) u32 {
    const m = u.mods orelse return d;
    var x = d;
    while (x != none) : (x = u.decl(x).next) if (m.isSame(u, x)) return x;
    return none;
}

/// Whether a call finds `d` by its arguments, whose classes and enumerations belong to the modules `of`:
/// also what the file that is compiled sees, and what those modules export, [basic.lookup.argdep].
pub fn visibleToCall(u: *const Unit, d: u32, of: []const Sym) bool {
    const m = u.mods orelse return true;
    if (m.isSeen(u, d, m.here().unit) or m.isSeen(u, d, 0)) return true;
    const y = attachedTo(u, d);
    if (y == none or std.mem.indexOfScalar(Sym, of, y) == null) return false;
    var r = m.refsOf(d);
    while (r != none) : (r = m.refs.at(r).next) {
        var s = m.records.at(m.refs.at(r).record).sights;
        while (s != none) : (s = m.sights.at(s).next) if (m.sights.at(s).how == .exported) return true;
    }
    return false;
}

/// The unit that is being read, for a using-directive or an unnamed namespace.
pub fn current(u: *const Unit) u32 {
    const m = u.mods orelse return none;
    return m.here().unit;
}
/// Whether such a one of unit `by` counts here.
pub fn follows(u: *const Unit, by: u32) bool {
    const m = u.mods orelse return true;
    if (by == none) return true;
    const from = m.here().unit;
    return by == from or (m.units[by].kind == .header and m.sees[from * m.units.len + by] != 0);
}

/// Functions with their bodies in a class are not inline, [class.mfct]: that is for the global module.
pub fn staysInline(p: *const Parser) bool {
    const m = p.u.mods orelse return true;
    return p.function != none or m.attachNow() == none;
}
/// `const int n = 1;` belongs to the module and not to one file, [basic.link].
pub fn sharesConstants(u: *const Unit) bool {
    const m = u.mods orelse return false;
    const r = m.here();
    return m.exporting or (r.part == .purview and m.units[r.unit].isInterface());
}

// ---- behind the parser ----

/// The module that declaration `d` is attached to, or none.
pub fn attachedTo(u: *const Unit, d: u32) Sym {
    const m = u.mods orelse return none;
    var x = d;
    // An instance is made by whoever needs it.
    while (u.decl(x).from != none) x = u.decl(x).from;
    if (x >= m.origins.len or !isOfSpace(u, u.decl(x))) return none;
    return m.origins.at(x).attach;
}

/// Whether another unit defines `d`, in its own file.
pub fn elsewhere(u: *const Unit, d: u32) bool {
    const m = u.mods orelse return false;
    if (d >= m.origins.len) return false;
    const r = m.origins.at(d).defined;
    return r != none and !m.isRecordOwned(r);
}
/// Whether that is text of a module, and not of its global part.
pub fn isModules(u: *const Unit, d: u32) bool {
    const m = u.mods orelse return false;
    const r = m.origins.at(d).defined;
    return r != none and !m.records.at(r).shared;
}

test {
    _ = @import("modules_test.sig");
}
