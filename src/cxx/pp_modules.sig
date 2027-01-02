//! @zpm/cxx: modules in the preprocessor. `module` and `import` are directives; what a module has is
//! read as text at its first import, once in a file, so that the parser gets a single line of tokens.
//! Marks between them (`Mark`) say which part belongs to which module, `Unit`; modules.sig does the rest.
//!
//! A module file is the text of the module after preprocessing, with a line in front that says for what
//! it was made. Imports in it stay imports, macros are gone. Where a module's source is given instead
//! of its module file, that is read, with none of the macros of whoever imports it.
//!
//! A header unit is the header, read in the same way; what it defines then holds for the importer too.

const std = @import("std");
const base = @import("base.sig");
const pp_ = @import("pp.sig");

const none = base.none;
const Error = base.Error;
const Sym = base.Sym;
const List = base.List;
const Preprocessor = pp_.Preprocessor;
const Token = pp_.Token;
const eql = std.mem.eql;

/// What is between the tokens, as the text of a pragma: `sig enter 3`.
pub const Mark = enum {
    /// The text of unit `n` begins, and ends.
    enter,
    end,
    /// `module;`
    global,
    /// `module m;`
    purview,
    /// `module :private;`
    private,
    /// The program's own: what of the global module such a module of the library exports (`std`: the
    /// namespace std, `all`: also the names of C).
    @"export",
};
pub const mark_prefix = "sig ";

/// The first line of a module file, up to what `Options.stamp` is.
pub const head = "#pragma sig bmi 1 ";

pub const Options = struct {
    ctx: *anyopaque,
    /// The path of what has the text of module `name` (`a.b`, or `a.b:p` of a partition), or null.
    find: *const fn (ctx: *anyopaque, name: []const u8) ?[]const u8,
    /// Without it the directives stay as they are, and nothing is read but what header units define.
    splice: bool = true,
    /// What a module file has to be made for: the processor, the standard and the like. One line.
    stamp: []const u8 = "",
    /// Without it nothing is left of the private part of the module: for module files.
    private: bool = true,
};

pub const Kind = enum { root, named, header };

/// A text that is one unit for the rules of modules. The first one is the file itself.
pub const Unit = struct {
    kind: Kind,
    /// It says itself which module it belongs to: `name`, and `part`, a partition.
    own: bool = false,
    interface: bool = false,
    name: Sym = none,
    part: Sym = none,
    /// Both together, as an import names them; of a header its path.
    full: Sym = none,
    file: u32 = none,
    loc: u32 = 0,
    /// The macros of a header unit, in `exports`.
    macros: [2]u32 = .{ 0, 0 },
    done: bool = false,

    /// Others can import it.
    pub fn isInterface(x: *const Unit) bool {
        return x.own and (x.interface or x.part != none);
    }
};

pub const Import = struct {
    /// Of `units`; `what` is none where nothing was read.
    by: u32,
    what: u32 = none,
    name: Sym,
    how: How,
    exported: bool = false,
    /// `module m;` imports the interface of m.
    implicit: bool = false,
    loc: u32,

    pub const How = enum { name, angle, quote };
};

const Frame = struct { unit: u32, kept: u32, once: u32 };

pub const max_units = 4000;

pub const State = struct {
    options: Options,
    units: List(Unit),
    imports: List(Import),
    /// The texts that are being read, the innermost last.
    frames: List(Frame),
    /// Names and their macros: of those who wait for the end of an import, one behind the other.
    kept: List([2]u32),
    /// The files read only once, in the same way.
    once: List(u32),
    exports: List([2]u32),
    /// Where the module files say others are: name and path.
    paths: List([2]Sym),
    /// What every text begins with: the macros of the target and the command line; those from
    /// `first_macro` on are the file's own.
    first: List([2]u32),
    first_macro: u32 = 0,
    ready: bool = false,
    y: struct { module: Sym, import: Sym, @"export": Sym, private: Sym },

    pub fn init(a: *base.Arena, symbols: *base.Symbols, options: Options, max_macros: u32) Error!State {
        var s: State = .{
            .options = options,
            .units = try .init(a, max_units),
            .imports = try .init(a, 20_000),
            .frames = try .init(a, 200),
            .kept = try .init(a, 8 * max_macros),
            .once = try .init(a, 20_000),
            .exports = try .init(a, 8 * max_macros),
            .paths = try .init(a, max_units),
            .first = try .init(a, 10_000),
            .y = .{
                .module = try symbols.intern("module"),
                .import = try symbols.intern("import"),
                .@"export" = try symbols.intern("export"),
                .private = try symbols.intern("private"),
            },
        };
        _ = try s.units.add(.{ .kind = .root });
        return s;
    }

    /// The unit whose text is read.
    pub fn current(s: *const State) u32 {
        return if (s.frames.len == 0) 0 else s.frames.at(s.frames.len - 1).unit;
    }
};

/// The file has begun: it may be a module file itself.
pub fn start(p: *Preprocessor) Error!void {
    const s = p.modules.?;
    p.top().finished = try isFinished(p, p.top().lexer.src, 0, p.topFile().path);
    if (p.options.predefined.len == 0) try begin(p, s);
}

/// The macros that every text has are there.
pub fn begin(p: *Preprocessor, s: *State) Error!void {
    if (s.ready) return;
    s.ready = true;
    for (p.symbols.list.slice(), 0..) |*e, k| if (e.macro != none) {
        _ = try s.first.add(.{ @intCast(k), e.macro });
    };
    s.first_macro = p.macros.len;
}

/// Whether `text` is a module file, and one of use.
fn isFinished(p: *Preprocessor, text: []const u8, loc: u32, path: Sym) Error!bool {
    const s = p.modules.?;
    if (std.mem.startsWith(u8, text, "CPCH")) return p.log.fail(loc, "'{s}' is a module file of another compiler", path);
    const rest = std.mem.cutPrefix(u8, text, head) orelse return false;
    const end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
    if (!eql(u8, std.mem.trim(u8, rest[0..end], " \r"), std.mem.trim(u8, s.options.stamp, " "))) {
        return p.log.fail(loc, "the module file '{s}' was made for another target, or with other options", path);
    }
    return true;
}

fn mark(p: *Preprocessor, m: Mark, n: ?u32, loc: u32) Error!void {
    if (!p.modules.?.options.splice) return;
    var buf: [40]u8 = undefined;
    const text = if (n) |k| std.fmt.bufPrint(&buf, mark_prefix ++ "{s} {d}", .{ @tagName(m), k }) else std.fmt.bufPrint(&buf, mark_prefix ++ "{s}", .{@tagName(m)});
    try p.emit(.{ .kind = .pragma, .flags = .{ .bol = true }, .sym = try p.symbols.intern(text catch unreachable), .loc = loc });
}

/// `#pragma sig ...`. Whether the parser has to see it.
pub fn pragma(p: *Preprocessor, text: []const u8) Error!bool {
    const s = p.modules orelse return false;
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    _ = it.next();
    const what = it.next() orelse return false;
    if (eql(u8, what, "path") and p.top().finished) {
        const name = it.next() orelse return false;
        _ = try s.paths.add(.{ try p.symbols.intern(name), try p.symbols.intern(std.mem.trim(u8, it.rest(), " \r")) });
    }
    return eql(u8, what, "export");
}

/// `t` begins a line and is `export`, `module` or `import`. False: it is no directive, and nothing was
/// read behind it.
pub fn directive(p: *Preprocessor, t: Token) Error!bool {
    const s = p.modules.?;
    const o = p.top();
    const before = o.lexer;
    const yes = read(p, s, t) catch |e| {
        // The rest of the line is of no use.
        if (e == error.Invalid and p.top() == o) o.lexer.endLine();
        return e;
    };
    if (!yes) o.lexer = before;
    return yes;
}

/// Whether the next token is one behind the last, on the same line.
fn follows(t: Token) bool {
    return !t.flags.bol and t.kind != .eof;
}

fn read(p: *Preprocessor, s: *State, first: Token) Error!bool {
    const o = p.top();
    var t = first;
    const exported = t.sym == s.y.@"export";
    if (exported) {
        t = try p.lexed();
        if (!follows(t) or t.kind != .ident) return false;
    }
    if (t.sym == s.y.module) return moduleLine(p, s, first, exported);
    if (t.sym != s.y.import) return false;
    // A header: read byte by byte.
    const line = std.mem.trimStart(u8, o.lexer.restOfLine(), " \t");
    if (line.len != 0 and (line[0] == '<' or line[0] == '"')) {
        const end = std.mem.indexOfScalarPos(u8, line, 1, if (line[0] == '<') '>' else '"') orelse return false;
        const name = try p.symbols.intern(line[1..end]);
        const rest = std.mem.trimStart(u8, line[end + 1 ..], " \t");
        if (rest.len == 0 or (rest[0] != ';' and rest[0] != '[')) return false;
        try again(p, s, first);
        try importHeader(p, s, name, line[0] == '"', exported, first.loc);
        return true;
    }
    var buf: [1024]u8 = undefined;
    var n: usize = 0;
    var next = try p.lexed();
    var full: Sym = undefined;
    if (follows(next) and next.kind == .colon) {
        next = try p.lexed();
        if (!try dotted(p, &next, &buf, &n)) return false;
        if (next.kind != .semi and next.kind != .l_square) return false;
        const x = s.units.at(s.current());
        if (!x.own) return p.log.fail(first.loc, "only a module imports its partitions", none);
        full = try partOf(p, x.name, buf[0..n]);
    } else {
        if (!try dotted(p, &next, &buf, &n)) return false;
        if (next.kind != .semi and next.kind != .l_square) return false;
        full = try p.symbols.intern(buf[0..n]);
    }
    try again(p, s, first);
    try import(p, s, full, exported, false, first.loc);
    return true;
}

/// The directive as it was written, where it stays; then up to its end.
fn again(p: *Preprocessor, s: *State, first: Token) Error!void {
    const f = p.topFile();
    const o = p.top();
    // Behind its first word.
    o.lexer.i = first.loc - f.base + @as(u32, @intCast(p.symbols.text(first.sym).len));
    o.lexer.bol = false;
    const stays = !s.options.splice and s.frames.len == 0;
    if (stays) try p.emit(first);
    while (true) {
        const t = try p.lexed();
        if (!follows(t)) return p.log.fail(first.loc, "';' is expected at the end of this line", none);
        if (stays) try p.emit(t);
        if (t.kind == .semi) return;
    }
}

/// `a.b.c` from `t` on, which is then what follows.
fn dotted(p: *Preprocessor, t: *Token, buf: []u8, n: *usize) Error!bool {
    while (true) {
        if (!follows(t.*) or t.kind != .ident) return false;
        const x = p.symbols.text(t.sym);
        if (n.* + x.len + 1 > buf.len) return error.NoSpace;
        @memcpy(buf[n.*..][0..x.len], x);
        n.* += x.len;
        t.* = try p.lexed();
        if (!follows(t.*)) return false;
        if (t.kind != .dot) return true;
        buf[n.*] = '.';
        n.* += 1;
        t.* = try p.lexed();
    }
}

fn partOf(p: *Preprocessor, name: Sym, part: []const u8) Error!Sym {
    var buf: [2048]u8 = undefined;
    return p.symbols.intern(std.fmt.bufPrint(&buf, "{s}:{s}", .{ p.symbols.text(name), part }) catch return error.NoSpace);
}

/// Behind `module`.
fn moduleLine(p: *Preprocessor, s: *State, first: Token, exported: bool) Error!bool {
    const me = s.current();
    const x = s.units.at(me);
    var t = try p.lexed();
    if (!follows(t)) return false;
    if (t.kind == .semi) {
        if (exported) return false;
        if (x.own) return p.log.fail(first.loc, "'module;' stands at the beginning of a file only", none);
        try again(p, s, first);
        try mark(p, .global, null, first.loc);
        return true;
    }
    var buf: [1024]u8 = undefined;
    var n: usize = 0;
    if (t.kind == .colon) {
        if (exported) return false;
        t = try p.lexed();
        if (!follows(t) or t.kind != .ident or t.sym != s.y.private) return false;
        t = try p.lexed();
        if (!follows(t) or t.kind != .semi) return false;
        if (!x.own or !x.interface or x.part != none) return p.log.fail(first.loc, "only the interface of a module has a private part", none);
        try again(p, s, first);
        try mark(p, .private, null, first.loc);
        if (!s.options.private and me == 0) p.mute = 1;
        return true;
    }
    if (!try dotted(p, &t, &buf, &n)) return false;
    var part: Sym = none;
    const name = try p.symbols.intern(buf[0..n]);
    if (t.kind == .colon) {
        t = try p.lexed();
        n = 0;
        if (!try dotted(p, &t, &buf, &n)) return false;
        part = try p.symbols.intern(buf[0..n]);
    }
    if (t.kind != .semi and t.kind != .l_square) return false;
    if (x.own) return p.log.fail(first.loc, "the file belongs to a module already", none);
    if (x.kind == .header) return p.log.fail(first.loc, "a header belongs to no module", none);
    const full = if (part == none) name else try partOf(p, name, p.symbols.text(part));
    if (x.kind == .named) {
        if (x.full != full) return p.log.fail(first.loc, "module '{s}' is imported, and its file has another one", x.full);
        if (!exported and part == none) return p.log.fail(first.loc, "the file of module '{s}' is not its interface", x.full);
    }
    x.own = true;
    x.interface = exported;
    x.name = name;
    x.part = part;
    x.full = full;
    x.loc = first.loc;
    try again(p, s, first);
    try mark(p, .purview, null, first.loc);
    if (!exported and part == none) try import(p, s, name, false, true, first.loc);
    return true;
}

fn import(p: *Preprocessor, s: *State, full: Sym, exported: bool, implicit: bool, loc: u32) Error!void {
    const me = s.current();
    var i: Import = .{ .by = me, .name = full, .how = .name, .exported = exported, .implicit = implicit, .loc = loc };
    if (!s.options.splice) {
        // Of those inside a header unit nobody has to know.
        if (me == 0) _ = try s.imports.add(i);
        return;
    }
    if (!implicit and s.units.at(me).full == full) return p.log.fail(loc, "module '{s}' imports itself", full);
    for (s.units.slice(), 0..) |*x, k| if (x.kind == .named and x.full == full) {
        if (!x.done) return p.log.fail(loc, "module '{s}' imports itself", full);
        i.what = @intCast(k);
        _ = try s.imports.add(i);
        return;
    };
    const f = try fileOf(p, s, full) orelse return p.log.fail(loc, "there is no module file of '{s}': -fmodule-file= and -fprebuilt-module-path= say where they are", full);
    const n = try s.units.add(.{ .kind = .named, .full = full, .file = f.file, .loc = loc });
    i.what = n;
    _ = try s.imports.add(i);
    return enter(p, s, n, f, loc);
}

const Found = struct { path: Sym, file: u32, dir: u32 = none, system: bool = true };

fn fileOf(p: *Preprocessor, s: *State, full: Sym) Error!?Found {
    var path: ?Sym = if (s.options.find(s.options.ctx, p.symbols.text(full))) |x| try p.symbols.intern(x) else null;
    if (path == null) for (s.paths.slice()) |x| {
        if (x[0] == full) path = x[1];
    };
    if (path) |x| {
        const file = try p.load(x) orelse return null;
        return .{ .path = x, .file = file };
    }
    // The library's own, beside its headers.
    const text = p.symbols.text(full);
    if (!eql(u8, text, "std") and !eql(u8, text, "std.compat")) return null;
    const own = try p.symbols.intern(if (text.len == 3) "../modules/std.cppm" else "../modules/std.compat.cppm");
    const f = try p.search(own, false, false) orelse return null;
    return .{ .path = f.path, .file = f.file };
}

fn importHeader(p: *Preprocessor, s: *State, name: Sym, quoted: bool, exported: bool, loc: u32) Error!void {
    const me = s.current();
    const f = try p.search(name, quoted, false) orelse return p.log.fail(loc, "file '{s}' not found", name);
    var i: Import = .{ .by = me, .name = name, .how = if (quoted) .quote else .angle, .exported = exported, .loc = loc };
    for (s.units.slice(), 0..) |*x, k| if (x.kind == .header and x.file == f.file) {
        if (!x.done) return p.log.fail(loc, "header unit '{s}' imports itself", name);
        i.what = @intCast(k);
        _ = try s.imports.add(i);
        return merge(p, s, x);
    };
    const n = try s.units.add(.{ .kind = .header, .full = f.path, .file = f.file, .loc = loc });
    i.what = n;
    _ = try s.imports.add(i);
    return enter(p, s, n, .{ .path = f.path, .file = f.file, .dir = f.dir, .system = f.system }, loc);
}

fn enter(p: *Preprocessor, s: *State, n: u32, f: Found, loc: u32) Error!void {
    const finished = if (s.units.at(n).kind == .named) try isFinished(p, p.loaded.at(f.file).src.?, loc, f.path) else false;
    _ = try s.frames.add(.{ .unit = n, .kept = s.kept.len, .once = s.once.len });
    for (p.symbols.list.slice(), 0..) |*e, k| if (e.macro != none) {
        _ = try s.kept.add(.{ @intCast(k), e.macro });
        e.macro = none;
    };
    for (s.first.slice()) |x| p.symbols.list.at(x[0]).macro = x[1];
    for (p.loaded.slice(), 0..) |*l, k| if (l.once) {
        _ = try s.once.add(@intCast(k));
        l.once = false;
    };
    try mark(p, .enter, n, loc);
    try p.enter(f.path, f.file, loc, f.system, f.dir);
    p.top().unit = n;
    p.top().finished = finished;
    if (!s.options.splice and p.mute == 0) p.mute = p.nopen;
}

/// The innermost file is a unit, and has ended.
pub fn leave(p: *Preprocessor, loc: u32) Error!void {
    const s = p.modules.?;
    const n = p.top().unit;
    // If something is wrong the end is reached again.
    p.top().unit = none;
    const x = s.units.at(n);
    const frame = s.frames.at(s.frames.len - 1).*;
    s.frames.len -= 1;
    x.done = true;
    if (x.kind == .named and !x.own) return p.log.fail(x.loc, "the file of module '{s}' does not say that it is one", x.full);
    if (x.kind == .header) {
        x.macros[0] = s.exports.len;
        for (p.symbols.list.slice(), 0..) |*e, k| if (e.macro != none and e.macro >= s.first_macro) {
            _ = try s.exports.add(.{ @intCast(k), e.macro });
        };
        x.macros[1] = s.exports.len;
    }
    for (p.symbols.list.slice()) |*e| e.macro = none;
    for (s.kept.from(frame.kept)) |y| p.symbols.list.at(y[0]).macro = y[1];
    s.kept.len = frame.kept;
    // What a header unit has read does not come again.
    if (x.kind != .header) for (p.loaded.slice()) |*l| {
        l.once = false;
    };
    for (s.once.from(frame.once)) |k| p.loaded.at(k).once = true;
    s.once.len = frame.once;
    try mark(p, .end, n, loc);
}
/// After `leave`, when the importer is the innermost file again.
pub fn left(p: *Preprocessor, n: u32) Error!void {
    const s = p.modules.?;
    const x = s.units.at(n);
    if (x.kind == .header) try merge(p, s, x);
}
fn merge(p: *Preprocessor, s: *State, x: *const Unit) Error!void {
    if (p.top().finished) return;
    for (s.exports.items[x.macros[0]..x.macros[1]]) |y| p.symbols.list.at(y[0]).macro = y[1];
}
