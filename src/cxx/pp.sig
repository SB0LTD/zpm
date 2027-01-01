//! @zpm/cxx: the preprocessor. Reads a file and everything it includes, and appends the tokens
//! that are left to `out`, keywords recognized.
//!
//! Macros are expanded with a stack of contexts: a macro's replacement is read before the rest of
//! what surrounds it, and the macro is off while its own replacement is being read. A name that
//! was met while off is never expanded afterwards.
//!
//! A position (`loc`) counts bytes over all files in the order they were entered; `where` turns
//! it into file, line and column. Tokens from a macro have the position of its use.

const std = @import("std");
const base = @import("base.sig");
const lex = @import("lex.sig");
const literal = @import("literal.sig");
const features = @import("features.sig");
const diagnostic = @import("diagnostic.sig");
const language = @import("language.sig");
const gnu_names = @import("gnu_names.sig");
const pragmas = @import("pragmas.sig");
const pp_modules = @import("pp_modules.sig");
const pp_tables = @import("pp_tables.sig");
const site_ = @import("site.sig");

const none = base.none;
const Error = base.Error;
const Sym = base.Sym;
const Kind = lex.Kind;
const List = base.List;

pub const Token = struct {
    kind: Kind,
    flags: Flags = .{},
    /// The spelling; `none` for operators.
    sym: Sym = none,
    loc: u32 = 0,

    pub const Flags = packed struct(u8) {
        bol: bool = false,
        space: bool = false,
        /// A macro's name that was met inside the macro.
        no_expand: bool = false,
        /// Of `>`: the next token is a `>` that follows without a space. `>>` arrives as two.
        glued: bool = false,
        /// In a file whose warnings do not matter.
        system: bool = false,
        /// Of macro_param in a body: written after `#`; next to `##`.
        stringize: bool = false,
        raw: bool = false,
        _: u1 = 0,
    };
};

/// How the preprocessor reads files. The text must stay until the end.
pub const Files = struct {
    ctx: *anyopaque,
    /// null when there is no such file.
    read: *const fn (ctx: *anyopaque, path: []const u8) ?[]const u8,
};

/// `framework`: `<A/b.h>` is `A.framework/Headers/b.h` there.
pub const Dir = struct { path: []const u8, system: bool = false, framework: bool = false };

pub const Options = struct {
    /// Only for `#include "..."`.
    quote_dirs: []const Dir = &.{},
    dirs: []const Dir = &.{},
    /// Text read before the main file: the target's macros, and those of the command line.
    predefined: []const u8 = "",
    /// `"Mmm dd yyyy"` and `"hh:mm:ss"`.
    date: []const u8 = "Jan  1 1970",
    time: []const u8 = "00:00:00",
    features: features.Options = .{},
    /// The source is assembly: a `#` in front of a line that is no directive begins a comment, one in a
    /// macro may stand before anything, and `##` makes what it makes.
    assembly: bool = false,
    /// The source is no C but text with directives, such as a script of Windows' resources: see
    /// `Lexer.loose`. Every `#pragma` stays, but for those of the preprocessor. For `pp_text.kept`.
    loose: bool = false,
    /// Remember where macros are defined and end, for `events`.
    events: bool = false,
    /// `-C`: comments that stand outside of directives are tokens, `other` and beginning with `/`.
    comments: bool = false,
    /// `-CC`: those in macros too, where the macros are used.
    macro_comments: bool = false,
    /// `-fmacro-prefix-map=from=to`: how the paths in `__FILE__` begin. The last one that fits counts.
    prefixes: []const [2][]const u8 = &.{},
    /// `--embed-dir`: where `#embed` looks besides the directory of the file.
    embed_dirs: []const Dir = &.{},
    /// `??=` is `#`, and so on.
    trigraphs: bool = false,
    /// `import` and `module` are directives, as from C++20 on.
    modules: ?pp_modules.Options = null,
    /// Long lists of numbers become one token: for the parser of this package only.
    tables: bool = false,
};

/// `#define`, or `#undef`, in front of the token `at` of `out`.
pub const Event = struct { at: u32, macro: u32, name: Sym, loc: u32 };

pub const Caps = struct {
    macros: u32 = 40_000,
    bodies: u32 = 600_000,
    work: u32 = 1_000_000,
    args: u32 = 500_000,
    contexts: u32 = 4096,
    files: u32 = 20_000,
    conditionals: u32 = 512,
    out: u32 = 4_000_000,
    /// `#pragma GCC diagnostic`
    diagnostics: u32 = 20_000,
    /// Only with `Options.keep`: names of macros' parameters, and literals that came from macros.
    param_names: u32 = 100_000,
    places: u32 = 1_000_000,
    lines: u32 = 2_000_000,
    tables: u32 = 100_000,
};

pub const Special = enum(u8) {
    no,
    file,
    file_name,
    base_file,
    line,
    counter,
    include_level,
    date,
    time,
    timestamp,
    pragma_operator,
    /// `__pragma(tokens)`, of Visual C++.
    pragma_tokens,
    // These take arguments.
    has_include,
    has_include_next,
    has_embed,
    has_builtin,
    has_feature,
    has_extension,
    has_attribute,
    has_cpp_attribute,
    has_c_attribute,
    has_declspec_attribute,
    has_warning,
    is_identifier,
    building_module,
};

const special_names = [_]struct { []const u8, Special }{
    .{ "__FILE__", .file },
    .{ "__FILE_NAME__", .file_name },
    .{ "__BASE_FILE__", .base_file },
    .{ "__LINE__", .line },
    .{ "__COUNTER__", .counter },
    .{ "__INCLUDE_LEVEL__", .include_level },
    .{ "__DATE__", .date },
    .{ "__TIME__", .time },
    .{ "__TIMESTAMP__", .timestamp },
    .{ "_Pragma", .pragma_operator },
    .{ "__pragma", .pragma_tokens },
    .{ "__has_include", .has_include },
    .{ "__has_include_next", .has_include_next },
    .{ "__has_embed", .has_embed },
    .{ "__has_builtin", .has_builtin },
    .{ "__has_feature", .has_feature },
    .{ "__has_extension", .has_extension },
    .{ "__has_attribute", .has_attribute },
    .{ "__has_cpp_attribute", .has_cpp_attribute },
    .{ "__has_c_attribute", .has_c_attribute },
    .{ "__has_declspec_attribute", .has_declspec_attribute },
    .{ "__has_warning", .has_warning },
    .{ "__is_identifier", .is_identifier },
    .{ "__building_module", .building_module },
};

pub const Macro = struct {
    name: Sym,
    body: u32 = 0,
    body_len: u32 = 0,
    params: u32 = 0,
    /// Function-like. The last parameter is the variable one if `variadic`.
    func: bool = false,
    variadic: bool = false,
    /// Being expanded.
    off: bool = false,
    special: Special = .no,
    loc: u32 = 0,
    /// Where the names of its parameters begin in `param_names`, with `Options.keep`.
    names: u32 = 0,
};

/// A literal that stood in a macro's replacement: `sym` is its text, `loc` where the outermost
/// macro is used. Its token has the position `first_place` plus its number.
pub const Place = struct { loc: u32, macro: u32, sym: Sym };
pub const first_place: u32 = 1 << 31;

const Context = struct {
    /// A range of `work`; `pos` is next.
    start: u32,
    pos: u32,
    end: u32,
    macro: u32 = none,
    /// Reading stops here: the end of an argument expanded on its own.
    stop: bool = false,
};

pub const File = struct {
    path: Sym,
    src: []const u8,
    /// Position of its first byte.
    base: u32,
    /// Of the `#include`; none for the first.
    from: u32,
    system: bool,
    /// Index in the search list, for include_next.
    dir: u32,
    /// From #line.
    line_delta: i32 = 0,
    name: Sym,
};

/// From `loc` on, up to the end of its file, lines have other numbers, and the file another name.
const LineMark = struct { loc: u32, delta: i32, name: Sym };

/// A loaded path.
const Loaded = struct {
    src: ?[]const u8,
    once: bool = false,
    /// It was read before.
    seen: bool = false,
    /// It has no trigraphs any more.
    plain: bool = false,
    /// The whole file is inside `#ifndef guard`.
    guard: Sym = none,
};

const Open = struct {
    file: u32,
    lexer: lex.Lexer,
    conds: u32,
    /// 0: nothing but blanks so far; 1: inside a guard that began the file; 2: after its #endif; 3: no guard.
    guard_state: u8 = 0,
    guard: Sym = none,
    /// The unit whose text the file is, of `pp_modules`.
    unit: u32 = none,
    /// It was read by a preprocessor before: nothing in it is a macro.
    finished: bool = false,
};

const Cond = struct {
    /// A branch was taken; the current one is; #else was seen; the whole is inside a skipped part.
    taken: bool,
    active: bool,
    seen_else: bool = false,
    dead: bool,
    loc: u32,
};

const max_include_depth = 200;

pub const Preprocessor = struct {
    arena: *base.Arena,
    symbols: *base.Symbols,
    log: *base.Log,
    reader: Files,
    options: Options,
    /// The files of `#embed`.
    embedded: List(Sym),
    macros: List(Macro),
    bodies: List(Token),
    work: List(Token),
    args: List(Token),
    contexts: List(Context),
    files: List(File),
    loaded: List(Loaded),
    conds: List(Cond),
    open: []Open,
    nopen: u32 = 0,
    next_base: u32 = 0,
    out: List(Token),
    /// Saved by push_macro: (name, macro).
    saved: List([2]u32),
    events: List(Event),
    /// `-imacros`: the tokens of this many open files and more are not wanted; 0: all are.
    mute: u32 = 0,
    /// The first token of a line became nothing: the next one begins the line.
    owes_line: bool = false,
    /// Visual C++: options for the linker, from `#pragma comment(lib, ...)` and the like.
    for_linker: List(Sym),
    param_names: List(Sym),
    places: List(Place),
    /// Somewhere a pragma forbids `a * b + c` in one step; it holds for the whole file here.
    no_contract: bool = false,
    /// Which warnings are on, and where that changes. For `Unit.warnings`.
    warnings: diagnostic.State,
    text_buf: []u8,
    counter: u32 = 0,
    /// Inside a directive's line.
    in_directive: bool = false,
    /// The arguments of a macro are read.
    collecting: u32 = 0,
    modules: ?*pp_modules.State = null,
    tables: List(pp_tables.Table),
    nest: pp_tables.Nest = .{},
    line_marks: List(LineMark),
    /// They are in the order of their positions: `run` is done.
    lines_sorted: bool = false,
    /// `##` is carried out for an object-like macro: what is no token is only wrong where the macro is used.
    defining: bool = false,
    y: Names,

    const Names = struct {
        va_args: Sym,
        va_opt: Sym,
        defined: Sym,
        once: Sym,
        dunder_has_include: Sym,
    };

    pub fn init(a: *base.Arena, symbols: *base.Symbols, log: *base.Log, reader: Files, options: Options, caps: Caps) Error!Preprocessor {
        var p: Preprocessor = .{
            .arena = a,
            .embedded = try .init(a, caps.files),
            .symbols = symbols,
            .log = log,
            .reader = reader,
            .options = options,
            .macros = try .init(a, caps.macros),
            .bodies = try .init(a, caps.bodies),
            .work = try .init(a, caps.work),
            .args = try .init(a, caps.args),
            .contexts = try .init(a, caps.contexts),
            .files = try .init(a, caps.files),
            .loaded = try .init(a, caps.files),
            .conds = try .init(a, caps.conditionals),
            .open = try a.take(Open, max_include_depth),
            .out = try .init(a, caps.out),
            .saved = try .init(a, 256),
            .events = try .init(a, if (options.events) 2 * caps.macros else 0),
            .for_linker = try .init(a, 512),
            .param_names = try .init(a, if (options.features.keep) caps.param_names else 1),
            .places = try .init(a, if (options.features.keep) caps.places else 1),
            .warnings = try .init(a, options.features.warnings, caps.diagnostics),
            .text_buf = try a.take(u8, 1 << 16),
            .line_marks = try .init(a, caps.lines),
            .tables = try .init(a, if (options.tables) caps.tables else 0),
            .y = .{
                .va_args = try symbols.intern("__VA_ARGS__"),
                .va_opt = try symbols.intern("__VA_OPT__"),
                .defined = try symbols.intern("defined"),
                .once = try symbols.intern("once"),
                .dunder_has_include = try symbols.intern("__has_include"),
            },
        };
        try language.words(symbols, &options.features);
        for (special_names) |s| {
            if (s[1] == .pragma_tokens and !options.features.msvc) continue;
            if (s[1] == .has_c_attribute and !options.features.c) continue;
            if (s[1] == .has_cpp_attribute and options.features.c) continue;
            const name = try symbols.intern(s[0]);
            symbols.list.at(name).macro = try p.macros.add(.{ .name = name, .special = s[1] });
        }
        if (options.modules) |x| {
            const s = try a.take(pp_modules.State, 1);
            s[0] = try .init(a, symbols, x, caps.macros);
            p.modules = &s[0];
        }
        return p;
    }

    /// Reads `path` and appends its tokens to `out`, `eof` last. An error in a directive or a
    /// macro is logged and reading goes on; the result is of use only if `log.errors` is 0.
    pub fn run(p: *Preprocessor, path: []const u8) Error!void {
        const main_path = try p.symbols.intern(path);
        const main = try p.load(main_path) orelse return p.log.fail(0, "cannot read '{s}'", main_path);
        try p.enter(main_path, main, none, false, none);
        defer p.sortLines();
        if (p.modules != null) try pp_modules.start(p);
        if (p.options.predefined.len != 0) {
            const name = try p.symbols.intern("<built-in>");
            const l = try p.loaded.add(.{ .src = p.options.predefined });
            p.symbols.list.at(name).file = l;
            try p.enter(name, l, none, true, none);
        }
        while (true) {
            const t = p.expanded() catch |e| switch (e) {
                error.Invalid => continue,
                error.NoSpace => return e,
            };
            if (t.kind == .at and p.options.features.objc) {
                const next = p.expanded() catch |e| switch (e) {
                    error.Invalid => continue,
                    error.NoSpace => return e,
                };
                p.moduleImport(t, next) catch |e| if (e == error.NoSpace) return e;
                if (next.kind == .eof) break;
                continue;
            }
            // Whatever was not wanted, the end is.
            if (t.kind == .eof) p.mute = 0;
            try p.emit(t);
            if (t.kind == .eof) break;
        }
    }

    fn sortLines(p: *Preprocessor) void {
        const Order = struct {
            fn less(_: void, x: LineMark, y: LineMark) bool {
                return x.loc < y.loc;
            }
        };
        std.mem.sortUnstable(LineMark, p.line_marks.slice(), {}, Order.less);
        p.lines_sorted = true;
    }
    pub const Lines = struct { delta: i32, name: Sym };
    /// What `#line` and its like say of `loc`, which is in `f`.
    pub fn linesAt(p: *const Preprocessor, f: *const File, loc: u32) Lines {
        if (!p.lines_sorted) return .{ .delta = f.line_delta, .name = f.name };
        var lo: u32 = 0;
        var hi: u32 = p.line_marks.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (p.line_marks.at(mid).loc <= loc) lo = mid + 1 else hi = mid;
        }
        if (lo == 0 or p.line_marks.at(lo - 1).loc < f.base) return .{ .delta = 0, .name = f.path };
        const x = p.line_marks.at(lo - 1);
        return .{ .delta = x.delta, .name = x.name };
    }

    pub fn emit(p: *Preprocessor, t: Token) Error!void {
        if (p.mute != 0) return;
        var x = t;
        if (p.owes_line and p.options.assembly) {
            x.flags.bol = true;
            x.flags.space = true;
        }
        p.owes_line = false;
        switch (t.kind) {
            .ident => {
                if (!p.options.assembly and !p.options.loose) x.kind = p.symbols.list.at(t.sym).kind;
                if (x.kind == .dropped) return;
            },
            .greater_greater => {
                x.kind = .greater;
                x.flags.glued = true;
                if (p.options.tables) p.nest.see(.greater);
                _ = try p.out.add(x);
                x.flags = .{ .system = t.flags.system };
            },
            else => {},
        }
        x.flags.no_expand = false;
        if (p.options.tables) p.nest.see(x.kind);
        _ = try p.out.add(x);
    }

    // ---- files ----

    /// The file at `path` in `loaded`, or null.
    pub fn load(p: *Preprocessor, path: Sym) Error!?u32 {
        const e = p.symbols.list.at(path);
        if (e.file == none) {
            const src = p.reader.read(p.reader.ctx, p.symbols.text(path));
            e.file = try p.loaded.add(.{ .src = src });
        }
        return if (p.loaded.at(e.file).src == null) null else e.file;
    }

    pub fn enter(p: *Preprocessor, path: Sym, file: u32, from: u32, system: bool, dir: u32) Error!void {
        const l = p.loaded.at(file);
        if (p.options.trigraphs and !l.plain) {
            l.plain = true;
            if (std.mem.indexOf(u8, l.src.?, "??") != null) {
                const to = try p.arena.take(u8, l.src.?.len);
                l.src = to[0..lex.replaceTrigraphs(to, l.src.?)];
            }
        }
        const src = l.src.?;
        const at = if (from == none) 0 else from;
        if (p.nopen == p.open.len) return p.log.fail(at, "#include is nested too deeply in '{s}'", path);
        const most = if (p.options.features.keep) first_place else none;
        if (src.len >= most - 1 - p.next_base) return error.NoSpace;
        const f = try p.files.add(.{ .path = path, .src = src, .base = p.next_base, .from = from, .system = system, .dir = dir, .name = path });
        p.next_base += @intCast(src.len + 1);
        p.open[p.nopen] = .{ .file = f, .lexer = .init(src), .conds = p.conds.len };
        p.open[p.nopen].lexer.assembly = p.options.assembly;
        p.open[p.nopen].lexer.loose = p.options.loose;
        p.open[p.nopen].lexer.dollars = p.options.features.dollars;
        p.open[p.nopen].lexer.c = p.options.features.c;
        p.nopen += 1;
    }

    pub const Where = struct { path: []const u8, line: u32, column: u32, from: u32 };

    /// The file, line and column (from 1) of a position.
    pub fn where(p: *const Preprocessor, at_loc: u32) Where {
        const loc = p.realLoc(at_loc);
        const f = p.fileAt(loc) orelse return .{ .path = "", .line = 0, .column = 0, .from = none };
        const at = @min(loc - f.base, f.src.len);
        const before = f.src[0..at];
        const line = std.mem.count(u8, before, "\n") + 1;
        const start = if (std.mem.lastIndexOfScalar(u8, before, '\n')) |i| i + 1 else 0;
        const lines = p.linesAt(f, loc);
        const shown = @as(i64, @intCast(line)) + lines.delta;
        return .{
            .path = p.symbols.text(lines.name),
            .line = if (shown > 0) @intCast(shown) else 0,
            .column = @intCast(at - start + 1),
            .from = f.from,
        };
    }

    /// `loc` in a file, also for a literal of a macro.
    pub fn realLoc(p: *const Preprocessor, loc: u32) u32 {
        return if (p.placeAt(loc)) |x| x.loc else loc;
    }
    /// The literal of a macro that `loc` stands for.
    pub fn placeAt(p: *const Preprocessor, loc: u32) ?Place {
        if (loc < first_place or loc - first_place >= p.places.len) return null;
        return p.places.at(loc - first_place).*;
    }

    pub fn fileAt(p: *const Preprocessor, at_loc: u32) ?*File {
        const loc = p.realLoc(at_loc);
        var lo: u32 = 0;
        var hi: u32 = p.files.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (p.files.at(mid).base <= loc) lo = mid + 1 else hi = mid;
        }
        return if (lo == 0) null else p.files.at(lo - 1);
    }

    pub fn top(p: *Preprocessor) *Open {
        return &p.open[p.nopen - 1];
    }
    pub fn topFile(p: *Preprocessor) *File {
        return p.files.at(p.top().file);
    }
    fn here(p: *Preprocessor) u32 {
        return p.topFile().base + p.top().lexer.i;
    }

    // ---- tokens before expansion ----

    /// The next token of the innermost file, as it is.
    pub fn lexed(p: *Preprocessor) Error!Token {
        const o = p.top();
        const r = o.lexer.next();
        const f = p.files.at(o.file);
        var t: Token = .{
            .kind = r.kind,
            .flags = .{ .bol = r.bol, .space = r.space, .system = f.system },
            .loc = f.base + r.start,
        };
        switch (r.kind) {
            .ident, .number, .char_lit, .string_lit, .other => {
                const s = o.lexer.spelling(r, p.text_buf) catch return error.NoSpace;
                t.sym = try p.symbols.intern(s);
                if (r.kind == .ident) t.kind = operatorWord(p.symbols.list.at(t.sym).kind);
            },
            else => {},
        }
        if (o.lexer.problem != .none and p.live()) {
            const text = switch (o.lexer.problem) {
                .comment => "the comment is not closed",
                .string => "the string is not closed",
                .char => "the character literal is not closed",
                .raw_string => "the raw string is not closed",
                .none => unreachable,
            };
            // It may be in a comment of `__asm { }` (ms_asm.sig); nothing else takes such a token.
            const comment = o.lexer.problem == .char and t.kind == .other and p.options.features.msvc;
            o.lexer.problem = .none;
            // An apostrophe in #error text is fine.
            if (!p.in_directive and !comment) return p.log.fail(t.loc, text, none);
        }
        return t;
    }

    fn operatorWord(k: Kind) Kind {
        return if (k.isPunct()) k else .ident;
    }

    fn live(p: *const Preprocessor) bool {
        return p.conds.len == 0 or p.conds.at(p.conds.len - 1).active;
    }

    /// The next token of the files outside directives; carries out the directives on the way.
    fn fileToken(p: *Preprocessor) Error!Token {
        while (true) {
            var t = try p.lexed();
            if (p.in_directive) return t;
            const o = p.top();
            // Also in front of a directive and of the end of a file.
            const comment = o.lexer.comment;
            if (p.options.comments and comment[1] != 0 and p.live()) try p.emit(.{
                .kind = .other,
                .flags = .{ .bol = t.flags.bol, .space = true },
                .sym = try p.symbols.intern(o.lexer.src[comment[0]..comment[1]]),
                .loc = p.files.at(o.file).base + comment[0],
            });
            if (t.kind == .hash and t.flags.bol) {
                try p.directive(t);
                continue;
            }
            if (t.kind == .eof) {
                if (p.conds.len > o.conds) {
                    const c = p.conds.at(p.conds.len - 1).*;
                    p.conds.len = o.conds;
                    return p.log.fail(c.loc, "this conditional has no #endif", none);
                }
                if (o.guard_state == 2) p.loaded.at(p.symbols.list.at(p.topFile().path).file).guard = o.guard;
                if (p.nopen == 1) return t;
                const n = o.unit;
                if (n != none) try pp_modules.leave(p, t.loc);
                p.nopen -= 1;
                if (p.nopen < p.mute) p.mute = 0;
                if (p.modules) |s| if (p.nopen == 1) try pp_modules.begin(p, s);
                if (n != none) try pp_modules.left(p, n);
                continue;
            }
            if (!p.live()) continue;
            if (o.finished) t.flags.no_expand = true;
            if (p.modules) |s| if (t.kind == .ident and t.flags.bol and p.collecting == 0 and (t.sym == s.y.import or t.sym == s.y.module or t.sym == s.y.@"export")) {
                if (try pp_modules.directive(p, t)) continue;
            };
            if (o.guard_state != 1) o.guard_state = 3;
            if (p.options.tables) switch (t.kind) {
                .number, .minus, .plus => if (p.contexts.len == 0 and p.collecting == 0) if (try pp_tables.take(p, t)) |x| return x,
                else => {},
            };
            return t;
        }
    }

    /// The next token without expansion: from the innermost context, then from the files.
    fn raw(p: *Preprocessor) Error!Token {
        while (p.contexts.len != 0) {
            const c = p.contexts.at(p.contexts.len - 1);
            if (c.pos < c.end) {
                const t = p.work.at(c.pos).*;
                c.pos += 1;
                if (t.kind == .placemarker) {
                    if (t.flags.bol and !p.inArgument()) p.owes_line = true;
                    continue;
                }
                return t;
            }
            if (c.stop) return .{ .kind = .arg_end };
            p.pop();
        }
        return p.fileToken();
    }

    /// What is read now belongs to the arguments of a macro.
    fn inArgument(p: *const Preprocessor) bool {
        for (p.contexts.slice()) |c| if (c.stop) return true;
        return false;
    }

    fn push(p: *Preprocessor, start: u32, macro: u32, stop: bool) Error!void {
        _ = try p.contexts.add(.{ .start = start, .pos = start, .end = p.work.len, .macro = macro, .stop = stop });
        if (macro != none) p.macros.at(macro).off = true;
    }
    fn pop(p: *Preprocessor) void {
        const c = p.contexts.at(p.contexts.len - 1).*;
        if (c.macro != none) p.macros.at(c.macro).off = false;
        p.work.len = c.start;
        p.contexts.len -= 1;
    }

    /// Whether `(` is the next token; nothing is consumed.
    fn parenNext(p: *Preprocessor) bool {
        var i = p.contexts.len;
        while (i > 0) {
            i -= 1;
            const c = p.contexts.at(i);
            for (p.work.items[c.pos..c.end]) |t| if (t.kind != .placemarker) return t.kind == .l_paren;
            if (c.stop) return false;
        }
        if (p.nopen == 0) return false;
        var l = p.top().lexer;
        return l.next().kind == .l_paren;
    }

    // ---- expansion ----

    fn isComment(p: *const Preprocessor, t: Token) bool {
        if (t.kind != .other or t.sym == none) return false;
        const s = p.symbols.text(t.sym);
        return s.len > 1 and s[0] == '/';
    }
    /// The comments in front of the last token of the text of a macro become a part of it. Where they
    /// would stand between a name and its arguments, or beside `#`, they go.
    fn keepComment(p: *Preprocessor, start: u32, next: Kind) Error!void {
        const o = p.top();
        const c = o.lexer.comment;
        if (!p.options.macro_comments or c[1] == 0 or next == .hash or next == .hash_hash or next == .l_paren) return;
        if (p.bodies.len != start) switch (p.bodies.at(p.bodies.len - 1).kind) {
            .hash, .hash_hash => return,
            else => {},
        };
        const s = o.lexer.src[c[0]..c[1]];
        if (s.len + 2 > p.text_buf.len) return error.NoSpace;
        // More can follow in its line: one with `//` gets an end.
        var n: usize = 0;
        while (n < s.len) {
            const rest = s[n..];
            if (std.mem.startsWith(u8, rest, "/*")) {
                const end = if (std.mem.indexOfPos(u8, rest, 2, "*/")) |e| e + 2 else rest.len;
                @memcpy(p.text_buf[n..][0..end], rest[0..end]);
                n += end;
            } else if (std.mem.startsWith(u8, rest, "//")) {
                @memcpy(p.text_buf[n..][0..rest.len], rest);
                p.text_buf[n + 1] = '*';
                // What it has of `*/` would end it before.
                var k = n + 2;
                while (k + 1 < s.len) : (k += 1) if (p.text_buf[k] == '*' and p.text_buf[k + 1] == '/') {
                    p.text_buf[k] = ' ';
                };
                n = s.len;
                p.text_buf[n..][0..2].* = "*/".*;
                n += 2;
                break;
            } else {
                p.text_buf[n] = rest[0];
                n += 1;
            }
        }
        _ = try p.bodies.add(.{
            .kind = .other,
            .flags = .{ .space = true },
            .sym = try p.symbols.intern(p.text_buf[0..n]),
            .loc = p.files.at(o.file).base + c[0],
        });
    }

    /// The next token after macro expansion.
    fn expanded(p: *Preprocessor) Error!Token {
        while (true) {
            var t = try p.raw();
            if (p.options.macro_comments and p.in_directive and isComment(p, t)) continue;
            if (t.kind == .other and t.flags.raw) {
                try p.noToken(t);
                continue;
            }
            if (t.kind != .ident or t.flags.no_expand) return t;
            const m = p.symbols.list.at(t.sym).macro;
            if (m == none) return t;
            const mac = p.macros.at(m);
            if (mac.off) {
                t.flags.no_expand = true;
                return t;
            }
            if (mac.special != .no) {
                if (@backingInt(mac.special) >= @backingInt(Special.pragma_operator) and !p.parenNext()) return t;
                return try p.special(mac.special, t) orelse continue;
            }
            if (!mac.func) {
                const start = p.work.len;
                _ = try p.work.addAll(p.bodies.items[mac.body..][0..mac.body_len]);
                try p.settle(start, t, m);
                try p.push(start, m, false);
                continue;
            }
            if (!p.parenNext()) return t;
            const args_at = p.args.len;
            defer p.args.len = args_at;
            const start = try p.substitute(m, t);
            try p.settle(start, t, m);
            try p.push(start, m, false);
        }
    }

    /// Gives the replacement from `start` the position and spacing of the macro's name.
    fn settle(p: *Preprocessor, start: u32, name: Token, macro: u32) Error!void {
        const ts = p.work.from(start);
        for (ts) |*t| {
            t.loc = if (p.options.features.keep and (t.kind == .number or t.kind == .char_lit or t.kind == .string_lit))
                try p.keepPlace(t.*, name.loc, macro)
            else
                name.loc;
            t.flags.bol = false;
            t.flags.system = name.flags.system;
        }
        if (ts.len != 0) {
            ts[0].flags.space = name.flags.space;
            ts[0].flags.bol = name.flags.bol;
        } else if (name.flags.bol and !p.inArgument()) p.owes_line = true;
    }

    /// The position of a literal in the replacement of `macro`. One of an argument has its own already.
    fn keepPlace(p: *Preprocessor, t: Token, use: u32, macro: u32) Error!u32 {
        const m = p.macros.at(macro);
        if (t.loc >= first_place) return t.loc;
        // What `#` and `##` made has none.
        if (t.loc != 0) {
            const body = p.bodies.items[m.body..][0..m.body_len];
            var own = false;
            for (body) |x| own = own or x.loc == t.loc;
            if (!own) return t.loc;
        }
        return first_place + try p.places.add(.{ .loc = p.realLoc(use), .macro = macro, .sym = t.sym });
    }

    const Arg = struct { start: u32, end: u32, ex_start: u32 = 0, ex_end: u32 = 0 };
    const max_args = 256;

    /// Reads a call's arguments into `args`. Returns how many there are; the variable ones are one.
    fn collect(p: *Preprocessor, name: Token, params: u32, variadic: bool, out: *[max_args]Arg) Error!u32 {
        _ = try p.raw(); // (
        var n: u32 = 0;
        var depth: u32 = 0;
        out[0] = .{ .start = p.args.len, .end = 0 };
        while (true) {
            const t = try p.raw();
            switch (t.kind) {
                .eof, .newline, .arg_end => {
                    if (t.kind == .eof) return p.log.fail(name.loc, "the arguments of macro '{s}' have no ')'", name.sym);
                    return p.log.fail(name.loc, "the arguments of macro '{s}' end too early", name.sym);
                },
                .l_paren => depth += 1,
                .r_paren => {
                    if (depth == 0) break;
                    depth -= 1;
                },
                .comma => if (depth == 0 and !(variadic and n + 1 >= params)) {
                    out[n].end = p.args.len;
                    n += 1;
                    if (n == max_args) return p.log.fail(name.loc, "macro '{s}' has too many arguments", name.sym);
                    out[n] = .{ .start = p.args.len, .end = 0 };
                    continue;
                },
                else => {},
            }
            _ = try p.args.add(t);
        }
        out[n].end = p.args.len;
        return n + 1;
    }

    /// Expands the arguments of a function-like macro and appends its replacement to `work`.
    fn substitute(p: *Preprocessor, m: u32, name: Token) Error!u32 {
        const mac = p.macros.at(m).*;
        var argv: [max_args]Arg = undefined;
        p.collecting += 1;
        defer p.collecting -= 1;
        var n = try p.collect(name, mac.params, mac.variadic, &argv);
        if (mac.params == 0) {
            if (n != 1 or argv[0].start != argv[0].end) return p.log.fail(name.loc, "macro '{s}' takes no arguments", name.sym);
        } else if (mac.variadic and n + 1 == mac.params) {
            // The variable arguments may be left out.
            argv[n] = .{ .start = p.args.len, .end = p.args.len };
            n += 1;
        } else if (n != mac.params) {
            return p.log.fail(name.loc, if (n < mac.params) "macro '{s}' needs more arguments" else "macro '{s}' has too many arguments", name.sym);
        }
        const body = p.bodies.items[mac.body..][0..mac.body_len];
        for (argv[0..mac.params], 0..) |*x, k| {
            var used = false;
            for (body) |t| {
                if (t.kind == .macro_param and t.sym == k and !t.flags.stringize and !t.flags.raw) used = true;
                if (t.kind == .ident and t.sym == p.y.va_opt) used = true;
            }
            if (used) try p.expandArg(x);
        }
        const start = p.work.len;
        try p.replace(body, &argv, mac.params, name);
        return start;
    }

    fn expandArg(p: *Preprocessor, x: *Arg) Error!void {
        const at = p.work.len;
        const depth = p.contexts.len;
        _ = try p.work.addAll(p.args.items[x.start..x.end]);
        try p.push(at, none, true);
        errdefer while (p.contexts.len > depth) p.pop();
        x.ex_start = p.args.len;
        while (true) {
            const t = try p.expanded();
            if (t.kind == .arg_end) break;
            _ = try p.args.add(t);
        }
        x.ex_end = p.args.len;
        p.pop();
    }

    /// Appends `body` with its parameters replaced.
    fn replace(p: *Preprocessor, body: []const Token, argv: *const [max_args]Arg, params: u32, name: Token) Error!void {
        const first = p.work.len;
        var paste = false;
        var i: usize = 0;
        while (i < body.len) : (i += 1) {
            const t = body[i];
            if (t.kind == .hash_hash and t.flags.raw) {
                paste = true;
                continue;
            }
            const at = p.work.len;
            var own_space = false;
            if (t.kind == .macro_param) {
                const x = argv[t.sym];
                if (t.flags.stringize) {
                    const s = try p.stringize(p.args.items[x.start..x.end]);
                    _ = try p.work.add(.{ .kind = .string_lit, .sym = s });
                } else if (t.flags.raw) {
                    // GNU: `, ## __VA_ARGS__` drops the comma when there is nothing after it.
                    const comma = paste and at > first and p.work.at(at - 1).kind == .comma and t.sym + 1 == params and i >= 2 and body[i - 2].kind == .comma;
                    if (comma) {
                        paste = false;
                        own_space = true;
                        if (x.start == x.end) {
                            p.work.at(at - 1).* = .{ .kind = .placemarker };
                        } else _ = try p.work.addAll(p.args.items[x.start..x.end]);
                    } else if (x.start == x.end) {
                        _ = try p.work.add(.{ .kind = .placemarker });
                    } else _ = try p.work.addAll(p.args.items[x.start..x.end]);
                } else _ = try p.work.addAll(p.args.items[x.ex_start..x.ex_end]);
            } else if (t.kind == .ident and t.sym == p.y.va_opt) {
                const end = vaOptEnd(body, i);
                const va = argv[params - 1];
                if (va.ex_end != va.ex_start) try p.replace(body[i + 2 .. end], argv, params, name);
                if (p.work.len == at) _ = try p.work.add(.{ .kind = .placemarker });
                i = end;
            } else _ = try p.work.add(t);
            if (p.work.len > at and !own_space) p.work.at(at).flags.space = t.flags.space;
            if (paste) {
                paste = false;
                if (at > first and p.work.len > at) {
                    p.work.at(at - 1).* = try p.join(p.work.at(at - 1).*, p.work.at(at).*, name);
                    const rest = p.work.from(at);
                    std.mem.copyForwards(Token, rest[0 .. rest.len - 1], rest[1..]);
                    p.work.len -= 1;
                }
            }
        }
    }

    /// Index of the `)` of `__VA_OPT__(...)` at `i`; `define` has checked that it is there.
    fn vaOptEnd(body: []const Token, i: usize) usize {
        var depth: u32 = 0;
        for (body[i + 1 ..], i + 1..) |t, k| switch (t.kind) {
            .l_paren => depth += 1,
            .r_paren => {
                depth -= 1;
                if (depth == 0) return k;
            },
            else => {},
        };
        return body.len;
    }

    fn spelled(p: *const Preprocessor, t: Token) []const u8 {
        return if (t.sym == none) t.kind.punct() else p.symbols.text(t.sym);
    }

    fn put(p: *Preprocessor, n: *usize, s: []const u8) Error!void {
        if (s.len > p.text_buf.len - n.*) return error.NoSpace;
        @memcpy(p.text_buf[n.*..][0..s.len], s);
        n.* += s.len;
    }

    fn stringize(p: *Preprocessor, ts: []const Token) Error!Sym {
        var n: usize = 0;
        try p.put(&n, "\"");
        for (ts, 0..) |t, i| {
            if (i != 0 and (t.flags.space or t.flags.bol)) try p.put(&n, " ");
            const s = p.spelled(t);
            if (t.kind == .string_lit or t.kind == .char_lit) {
                for (s) |c| {
                    if (c == '"' or c == '\\') try p.put(&n, "\\");
                    if (c == '\n') try p.put(&n, "\\n") else try p.put(&n, &.{c});
                }
            } else try p.put(&n, s);
        }
        try p.put(&n, "\"");
        return p.symbols.intern(p.text_buf[0..n]);
    }

    fn join(p: *Preprocessor, a: Token, b: Token, name: Token) Error!Token {
        if (b.kind == .placemarker) return a;
        if (a.kind == .placemarker) {
            var r = b;
            r.flags.space = a.flags.space;
            return r;
        }
        var n: usize = 0;
        try p.put(&n, p.spelled(a));
        try p.put(&n, p.spelled(b));
        const text = p.text_buf[0..n];
        var l: lex.Lexer = .init(text);
        l.assembly = p.options.assembly;
        l.loose = p.options.loose;
        l.dollars = p.options.features.dollars;
        l.c = p.options.features.c;
        const r = l.next();
        if (r.end != n or r.kind == .other or r.kind == .eof or r.start != 0) {
            if (p.options.assembly or p.options.loose) return .{ .kind = .other, .flags = .{ .space = a.flags.space }, .sym = try p.symbols.intern(text), .loc = name.loc };
            // `raw` tells it from a character of the text that is no token either.
            const bad: Token = .{ .kind = .other, .flags = .{ .space = a.flags.space, .raw = true }, .sym = try p.symbols.intern(text), .loc = name.loc };
            if (p.defining or p.makesComment(bad)) return bad;
            return p.log.fail(name.loc, "'##' makes '{s}', which is no token", bad.sym);
        }
        var t: Token = .{ .kind = r.kind, .flags = .{ .space = a.flags.space } };
        if (!r.kind.isPunct()) {
            t.sym = try p.symbols.intern(text);
            if (t.kind == .ident) t.kind = operatorWord(p.symbols.list.at(t.sym).kind);
        }
        return t;
    }

    /// `/##/`, as wtypes.h has it.
    fn makesComment(p: *const Preprocessor, t: Token) bool {
        const o = &p.options.features;
        return (o.msvc or o.ms_extensions) and std.mem.eql(u8, p.symbols.text(t.sym), "//");
    }

    /// What `##` made is no token: an error, or with Microsoft's extensions a comment to the end of the line that
    /// the macro stands in.
    fn noToken(p: *Preprocessor, t: Token) Error!void {
        if (!p.makesComment(t)) return p.log.fail(t.loc, "'##' makes '{s}', which is no token", t.sym);
        while (p.contexts.len != 0) {
            if (p.contexts.at(p.contexts.len - 1).stop) return p.log.fail(t.loc, "a comment that '##' makes cannot begin inside the arguments of a macro", none);
            p.pop();
        }
        const o = p.top();
        while (true) {
            const before = o.lexer;
            const r = o.lexer.next();
            if (r.kind == .eof or r.kind == .newline or r.bol) {
                o.lexer = before;
                return;
            }
            // Nothing in a comment is wrong.
            o.lexer.problem = .none;
        }
    }

    // ---- macros the preprocessor knows ----

    fn numberToken(p: *Preprocessor, name: Token, x: u64) Error!Token {
        var buf: [24]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{d}", .{x}) catch unreachable;
        return .{ .kind = .number, .flags = name.flags, .sym = try p.symbols.intern(s), .loc = name.loc };
    }

    fn stringToken(p: *Preprocessor, name: Token, s: []const u8) Error!Token {
        return p.stringOf(name, .{ "", s });
    }
    /// The path of a file, as the program is to see it.
    fn pathToken(p: *Preprocessor, name: Token, path: []const u8) Error!Token {
        var parts: [2][]const u8 = .{ "", path };
        for (p.options.prefixes) |x| {
            if (std.mem.startsWith(u8, path, x[0])) parts = .{ x[1], path[x[0].len..] };
        }
        return p.stringOf(name, parts);
    }
    fn stringOf(p: *Preprocessor, name: Token, parts: [2][]const u8) Error!Token {
        // They may be a symbol's text, never text_buf.
        var n: usize = 0;
        try p.put(&n, "\"");
        for (parts) |s| for (s) |c| {
            if (c == '"' or c == '\\') try p.put(&n, "\\");
            try p.put(&n, &.{c});
        };
        try p.put(&n, "\"");
        return .{ .kind = .string_lit, .flags = name.flags, .sym = try p.symbols.intern(p.text_buf[0..n]), .loc = name.loc };
    }

    /// null: it left no token.
    fn special(p: *Preprocessor, s: Special, name: Token) Error!?Token {
        switch (s) {
            .no => unreachable,
            .file => return try p.pathToken(name, p.symbols.text(p.topFile().name)),
            .file_name => {
                const path = p.symbols.text(p.topFile().name);
                const slash = std.mem.lastIndexOfAny(u8, path, "/\\");
                return try p.stringToken(name, if (slash) |i| path[i + 1 ..] else path);
            },
            .base_file => return try p.pathToken(name, p.symbols.text(p.files.at(0).name)),
            .line => return try p.numberToken(name, p.where(name.loc).line),
            .counter => {
                p.counter += 1;
                return try p.numberToken(name, p.counter - 1);
            },
            .include_level => return try p.numberToken(name, p.nopen - 1),
            .date => return try p.stringToken(name, p.options.date),
            .time => return try p.stringToken(name, p.options.time),
            .timestamp => {
                var buf: [64]u8 = undefined;
                const d = p.options.date;
                if (d.len != 11) return try p.stringToken(name, d);
                const x = std.fmt.bufPrint(&buf, "??? {s} {s} {s}", .{ d[0..6], p.options.time, d[7..] }) catch return error.NoSpace;
                return try p.stringToken(name, x);
            },
            .pragma_operator => {
                var argv: [max_args]Arg = undefined;
                const at = p.args.len;
                defer p.args.len = at;
                const n = try p.collect(name, 1, false, &argv);
                // The string may be what a macro makes.
                try p.expandArg(&argv[0]);
                const x = p.args.items[argv[0].ex_start..argv[0].ex_end];
                if (n != 1 or x.len != 1 or x[0].kind != .string_lit) return p.log.fail(name.loc, "_Pragma takes one string", none);
                const t = literal.split(p.symbols.text(x[0].sym)) catch return p.log.fail(name.loc, "_Pragma takes one string", none);
                var i: usize = 0;
                var len: usize = 0;
                while (i < t.body.len) : (i += 1) {
                    if (!t.raw and t.body[i] == '\\' and i + 1 < t.body.len and (t.body[i + 1] == '"' or t.body[i + 1] == '\\')) i += 1;
                    try p.put(&len, t.body[i .. i + 1]);
                }
                const text = try p.symbols.intern(std.mem.trim(u8, p.text_buf[0..len], " \t"));
                return p.pragma(p.symbols.text(text), name);
            },
            .pragma_tokens => {
                var argv: [max_args]Arg = undefined;
                const at = p.args.len;
                defer p.args.len = at;
                // Commas are a part of it.
                if (try p.collect(name, 1, true, &argv) != 1) return p.log.fail(name.loc, "__pragma needs its text in parentheses", none);
                try p.expandArg(&argv[0]);
                var len: usize = 0;
                for (p.args.items[argv[0].ex_start..argv[0].ex_end]) |x| {
                    if (len != 0 and x.flags.space) try p.put(&len, " ");
                    try p.put(&len, p.spelled(x));
                }
                const text = try p.symbols.intern(std.mem.trim(u8, p.text_buf[0..len], " \t"));
                return p.pragma(p.symbols.text(text), name);
            },
            .has_embed => return try p.hasEmbed(name),
            .has_include, .has_include_next => return try p.hasInclude(s == .has_include_next, name),
            else => {
                var argv: [max_args]Arg = undefined;
                const at = p.args.len;
                defer p.args.len = at;
                const n = try p.collect(name, 1, false, &argv);
                const x = p.args.items[argv[0].start..argv[0].end];
                if (n != 1 or x.len == 0) return p.log.fail(name.loc, "'{s}' takes one name", name.sym);
                // There are no modules of headers.
                if (s == .building_module) return try p.numberToken(name, 0);
                if (s == .has_warning) {
                    if (x[0].kind != .string_lit) return p.log.fail(name.loc, "'{s}' takes one string", name.sym);
                    // Every warning can be named in a pragma: none is an error.
                    return try p.numberToken(name, 1);
                }
                var scope: []const u8 = "";
                var word = x[0];
                if (x.len == 3 and x[1].kind == .colon_colon) {
                    scope = p.symbols.text(x[0].sym);
                    word = x[2];
                } else if (x.len != 1) return p.log.fail(name.loc, "'{s}' takes one name", name.sym);
                if (s == .is_identifier) {
                    const plain = word.kind == .ident and p.symbols.list.at(word.sym).kind == .ident;
                    return try p.numberToken(name, @intFromBool(plain));
                }
                if (word.kind != .ident) return p.log.fail(name.loc, "'{s}' takes one name", name.sym);
                const w = p.symbols.text(word.sym);
                const o = &p.options.features;
                return try p.numberToken(name, switch (s) {
                    .has_builtin => @intFromBool((features.hasBuiltin(w) and !(o.c and site_.isOfCxx(w))) or features.hasVectorBuiltin(o, w) or (o.c and gnu_names.hasOfC(w))),
                    .has_feature => @intFromBool(features.hasFeature(o, w)),
                    .has_extension => @intFromBool(features.hasExtension(o, w)),
                    .has_attribute => if (features.hasTarget(o, w)) 1 else features.hasAttribute("gnu", w),
                    .has_cpp_attribute => if (scope.len != 0 and features.hasTarget(o, w)) 1 else features.hasAttributeFor(o, scope, w),
                    .has_c_attribute => if (scope.len != 0 and features.hasTarget(o, w)) 1 else features.hasCAttribute(o, scope, w),
                    .has_declspec_attribute => @intFromBool(o.msvc and features.hasDeclspec(w)),
                    else => unreachable,
                });
            },
        }
    }

    fn hasInclude(p: *Preprocessor, next: bool, name: Token) Error!Token {
        const h = try p.headerName(name);
        if ((try p.raw()).kind != .r_paren) return p.log.fail(name.loc, "'{s}' has no ')'", name.sym);
        return p.numberToken(name, @intFromBool(try p.search(h.name, h.quoted, next) != null));
    }

    const Header = struct { name: Sym, quoted: bool };
    /// Behind `__has_include` and the like: `(` and the name of a file.
    fn headerName(p: *Preprocessor, name: Token) Error!Header {
        _ = try p.raw(); // (
        var t = try p.raw();
        // The name may come from a macro.
        if (t.kind == .ident) {
            const at = p.work.len;
            _ = try p.work.add(t);
            try p.push(at, none, false);
            t = try p.expanded();
        }
        var quoted = true;
        var n: usize = 0;
        if (t.kind == .string_lit) {
            const s = p.symbols.text(t.sym);
            if (s.len >= 2) try p.put(&n, s[1 .. s.len - 1]);
        } else if (t.kind == .less) {
            quoted = false;
            while (true) {
                const x = try p.raw();
                if (x.kind == .greater) break;
                if (x.kind == .eof or x.kind == .newline or x.kind == .arg_end) return p.log.fail(name.loc, "'{s}' needs \"file\" or <file>", name.sym);
                if (x.flags.space and n != 0) try p.put(&n, " ");
                // spelled() of a symbol never points into text_buf.
                try p.put(&n, p.spelled(x));
            }
        } else return p.log.fail(name.loc, "'{s}' needs \"file\" or <file>", name.sym);
        return .{ .name = try p.symbols.intern(p.text_buf[0..n]), .quoted = quoted };
    }

    // ---- #embed ----

    /// What stands behind the name of the file: ranges of `args`, from the first to behind the last.
    const Embed = struct {
        limit: u64 = std.math.maxInt(u64),
        offset: u64 = 0,
        prefix: [2]u32 = .{ 0, 0 },
        suffix: [2]u32 = .{ 0, 0 },
        if_empty: [2]u32 = .{ 0, 0 },

        fn part(e: *const Embed, bytes: []const u8) []const u8 {
            const rest = bytes[@intCast(@min(e.offset, bytes.len))..];
            return rest[0..@intCast(@min(e.limit, rest.len))];
        }
    };

    /// Reads the parameters in `args` from `from` on. null: there is one that nobody knows.
    fn embedParameters(p: *Preprocessor, from: u32, loc: u32) Error!?Embed {
        var e: Embed = .{};
        var i = from;
        while (i < p.args.len) {
            if (p.token(i) != .ident) return p.log.fail(loc, "the name of a parameter of #embed is expected here", none);
            var word = p.symbols.text(p.args.at(i).sym);
            i += 1;
            var own = true;
            if (p.token(i) == .colon_colon) {
                own = std.mem.eql(u8, word, "clang") or std.mem.eql(u8, word, "gnu");
                if (p.token(i + 1) != .ident) return p.log.fail(loc, "the name of a parameter of #embed is expected here", none);
                word = p.symbols.text(p.args.at(i + 1).sym);
                i += 2;
                if (!std.mem.eql(u8, word, "offset") and !std.mem.eql(u8, word, "__offset__")) own = false;
            } else if (std.mem.eql(u8, word, "offset") or std.mem.eql(u8, word, "__offset__")) own = false;
            if (word.len > 4 and std.mem.startsWith(u8, word, "__") and std.mem.endsWith(u8, word, "__")) word = word[2 .. word.len - 2];
            var range: [2]u32 = .{ i, i };
            if (p.token(i) == .l_paren) {
                var depth: u32 = 0;
                while (true) : (i += 1) switch (p.token(i)) {
                    .l_paren, .l_square, .l_brace => depth += 1,
                    .r_paren, .r_square, .r_brace => {
                        depth -= 1;
                        if (depth == 0) break;
                    },
                    .newline => return p.log.fail(loc, "a parameter of #embed has no ')'", none),
                    else => {},
                };
                range = .{ range[0] + 1, i };
                i += 1;
            } else own = false;
            const Known = enum { limit, offset, prefix, suffix, if_empty };
            const which = (if (own) std.meta.stringToEnum(Known, word) else null) orelse return null;
            switch (which) {
                .limit, .offset => {
                    var at = range[0];
                    const v = try p.conditional(&at, loc, true);
                    if (at != range[1] or (!v.unsigned and v.v >> 63 != 0)) return p.log.fail(loc, "a number that is not negative is expected in #embed", none);
                    if (which == .limit) e.limit = v.v else e.offset = v.v;
                },
                .prefix => e.prefix = range,
                .suffix => e.suffix = range,
                .if_empty => e.if_empty = range,
            }
        }
        return e;
    }

    /// The number of the file in `loaded`.
    fn searchEmbed(p: *Preprocessor, name: Sym, quoted: bool) Error!?struct { path: Sym, file: u32 } {
        const text = p.symbols.text(name);
        if (text.len == 0) return null;
        if (text[0] == '/' or text[0] == '\\' or (text.len > 1 and text[1] == ':')) return if (try p.load(name)) |f| .{ .path = name, .file = f } else null;
        if (quoted) {
            const own = p.symbols.text(p.topFile().path);
            const slash = std.mem.lastIndexOfAny(u8, own, "/\\");
            const path = try p.joinPath(if (slash) |k| own[0 .. k + 1] else "", name);
            if (try p.load(path)) |f| return .{ .path = path, .file = f };
        }
        for (p.options.embed_dirs) |d| {
            const path = try p.joinPath(d.path, name);
            if (try p.load(path)) |f| return .{ .path = path, .file = f };
        }
        return null;
    }

    fn hasEmbed(p: *Preprocessor, name: Token) Error!Token {
        const h = try p.headerName(name);
        const at = p.args.len;
        defer p.args.len = at;
        var depth: u32 = 0;
        while (true) {
            const t = try p.expanded();
            switch (t.kind) {
                .l_paren => depth += 1,
                .r_paren => {
                    if (depth == 0) break;
                    depth -= 1;
                },
                .newline, .eof, .arg_end => return p.log.fail(name.loc, "'{s}' has no ')'", name.sym),
                else => {},
            }
            _ = try p.args.add(t);
        }
        const e = try p.embedParameters(at, name.loc) orelse return p.numberToken(name, 0);
        const f = try p.searchEmbed(h.name, h.quoted) orelse return p.numberToken(name, 0);
        return p.numberToken(name, if (e.part(p.loaded.at(f.file).src.?).len == 0) 2 else 1);
    }

    fn embed(p: *Preprocessor, hash: Token) Error!void {
        const o = p.top();
        const at = p.args.len;
        defer p.args.len = at;
        const line = o.lexer.restOfLine();
        const lead = std.mem.trimStart(u8, line, " \t");
        var name: Sym = none;
        var quoted = true;
        var from = at;
        if (lead.len != 0 and (lead[0] == '<' or lead[0] == '"')) {
            quoted = lead[0] == '"';
            const end = std.mem.indexOfScalarPos(u8, lead, 1, if (quoted) '"' else '>') orelse
                return p.log.fail(hash.loc, "#embed has no closing quote", none);
            name = try p.symbols.intern(lead[1..end]);
            o.lexer.i += @intCast(line.len - lead.len + end + 1);
            try p.restExpanded(false);
        } else {
            try p.restExpanded(false);
            const ts = p.args.from(at);
            if (ts.len != 0 and ts[0].kind == .string_lit and p.symbols.text(ts[0].sym)[0] == '"') {
                const s = p.symbols.text(ts[0].sym);
                name = try p.symbols.intern(s[1 .. s.len - 1]);
                from += 1;
            } else if (ts.len != 0 and ts[0].kind == .less) {
                quoted = false;
                var n: usize = 0;
                var k: u32 = 1;
                while (k < ts.len and ts[k].kind != .greater) : (k += 1) {
                    if (k != 1 and ts[k].flags.space) try p.put(&n, " ");
                    try p.put(&n, p.spelled(ts[k]));
                }
                if (k == ts.len) return p.log.fail(hash.loc, "#embed has no closing quote", none);
                name = try p.symbols.intern(p.text_buf[0..n]);
                from += k + 1;
            } else return p.log.fail(hash.loc, "#embed needs \"file\" or <file>", none);
        }
        const e = try p.embedParameters(from, hash.loc) orelse return p.log.fail(hash.loc, "this parameter of #embed is not known", none);
        const f = try p.searchEmbed(name, quoted) orelse return p.log.fail(hash.loc, "file '{s}' not found", name);
        _ = try p.embedded.add(f.path);
        const bytes = e.part(p.loaded.at(f.file).src.?);
        if (bytes.len == 0) return p.emitArgs(e.if_empty);
        try p.emitArgs(e.prefix);
        if (p.options.tables) if (try pp_tables.embed(p, hash, bytes)) return p.emitArgs(e.suffix);
        var names: [256]Sym = @splat(none);
        for (bytes, 0..) |b, k| {
            if (k != 0) try p.emit(.{ .kind = .comma, .loc = hash.loc });
            if (names[b] == none) names[b] = (try p.numberToken(hash, b)).sym;
            try p.emit(.{ .kind = .number, .flags = .{ .space = true }, .sym = names[b], .loc = hash.loc });
        }
        try p.emitArgs(e.suffix);
    }
    fn emitArgs(p: *Preprocessor, range: [2]u32) Error!void {
        for (p.args.items[range[0]..range[1]]) |t| {
            var x = t;
            x.flags.space = true;
            try p.emit(x);
        }
    }

    // ---- includes ----

    const Found = struct { path: Sym, file: u32, dir: u32, system: bool };

    fn joinPath(p: *Preprocessor, dir: []const u8, name: Sym) Error!Sym {
        var n: usize = 0;
        try p.put(&n, dir);
        if (dir.len != 0 and dir[dir.len - 1] != '/' and dir[dir.len - 1] != '\\') try p.put(&n, "/");
        try p.put(&n, p.symbols.text(name));
        return p.symbols.intern(p.text_buf[0..n]);
    }

    pub fn search(p: *Preprocessor, name: Sym, quoted: bool, next: bool) Error!?Found {
        const text = p.symbols.text(name);
        if (text.len == 0) return null;
        const from = p.topFile().*;
        if (text[0] == '/' or text[0] == '\\' or (text.len > 1 and text[1] == ':')) {
            const f = try p.load(name) orelse return null;
            return .{ .path = name, .file = f, .dir = none, .system = from.system };
        }
        const nq: u32 = @intCast(p.options.quote_dirs.len);
        // Directories are numbered: those for quotes, then the others.
        var i: u32 = if (quoted) 0 else nq;
        if (next and from.dir != none) {
            i = @max(i, from.dir + 1);
        } else if (quoted) {
            // A module file is not where its text comes from.
            const own = p.symbols.text(if (p.top().finished) from.name else from.path);
            const slash = std.mem.lastIndexOfAny(u8, own, "/\\");
            const path = try p.joinPath(if (slash) |k| own[0 .. k + 1] else "", name);
            if (try p.load(path)) |f| return .{ .path = path, .file = f, .dir = from.dir, .system = from.system };
        }
        while (i < nq + p.options.dirs.len) : (i += 1) {
            const d = if (i < nq) p.options.quote_dirs[i] else p.options.dirs[i - nq];
            var inner = name;
            if (d.framework) inner = try p.inFramework(name, false) orelse continue;
            const path = try p.joinPath(d.path, inner);
            if (try p.load(path)) |f| return .{ .path = path, .file = f, .dir = i, .system = d.system };
            if (!d.framework) continue;
            const private = try p.joinPath(d.path, (try p.inFramework(name, true)).?);
            if (try p.load(private)) |f| return .{ .path = private, .file = f, .dir = i, .system = d.system };
        }
        return try p.inUmbrella(name, from);
    }

    /// `A/b.h` as `A.framework/Headers/b.h`; null without a directory in the name.
    fn inFramework(p: *Preprocessor, name: Sym, private: bool) Error!?Sym {
        const text = p.symbols.text(name);
        const slash = std.mem.indexOfScalar(u8, text, '/') orelse return null;
        var n: usize = 0;
        try p.put(&n, text[0..slash]);
        try p.put(&n, if (private) ".framework/PrivateHeaders" else ".framework/Headers");
        try p.put(&n, text[slash..]);
        return try p.symbols.intern(p.text_buf[0..n]);
    }

    /// A header of `X.framework` finds those of the frameworks inside it, `X.framework/Frameworks`.
    fn inUmbrella(p: *Preprocessor, name: Sym, from: File) Error!?Found {
        const inner = try p.inFramework(name, false) orelse return null;
        const own = p.symbols.text(from.path);
        var end = own.len;
        while (std.mem.lastIndexOf(u8, own[0..end], ".framework/")) |k| : (end = k) {
            const dir = own[0 .. k + ".framework/".len];
            var n: usize = 0;
            try p.put(&n, dir);
            try p.put(&n, "Frameworks/");
            try p.put(&n, p.symbols.text(inner));
            const path = try p.symbols.intern(p.text_buf[0..n]);
            if (try p.load(path)) |f| return .{ .path = path, .file = f, .dir = from.dir, .system = from.system };
        }
        return null;
    }

    fn include(p: *Preprocessor, hash: Token, how: Directive) Error!void {
        const next = how == .include_next;
        const o = p.top();
        // The header's name is read byte by byte.
        const line = o.lexer.restOfLine();
        const lead = std.mem.trimStart(u8, line, " \t");
        var quoted = true;
        var name: Sym = none;
        if (lead.len != 0 and (lead[0] == '<' or lead[0] == '"')) {
            quoted = lead[0] == '"';
            const end = std.mem.indexOfScalarPos(u8, lead, 1, if (quoted) '"' else '>') orelse
                return p.log.fail(hash.loc, "#include has no closing quote", none);
            name = try p.symbols.intern(lead[1..end]);
        } else {
            const at = p.args.len;
            defer p.args.len = at;
            try p.restExpanded(false);
            const ts = p.args.from(at);
            if (ts.len == 1 and ts[0].kind == .string_lit) {
                const s = p.symbols.text(ts[0].sym);
                name = try p.symbols.intern(s[1 .. s.len - 1]);
            } else if (ts.len > 2 and ts[0].kind == .less and ts[ts.len - 1].kind == .greater) {
                quoted = false;
                var n: usize = 0;
                for (ts[1 .. ts.len - 1], 0..) |t, k| {
                    if (k != 0 and t.flags.space) try p.put(&n, " ");
                    try p.put(&n, p.spelled(t));
                }
                name = try p.symbols.intern(p.text_buf[0..n]);
            } else return p.log.fail(hash.loc, "#include needs \"file\" or <file>", none);
        }
        const f = try p.search(name, quoted, next) orelse return p.log.fail(hash.loc, "file '{s}' not found", name);
        p.finishLine();
        return p.enterFound(f, hash.loc, how == .import);
    }

    /// `once`: `#import`; whoever asks for the file again does not get it, however he asks.
    fn enterFound(p: *Preprocessor, f: Found, loc: u32, once: bool) Error!void {
        const l = p.loaded.at(f.file);
        if (l.once or (once and l.seen) or (l.guard != none and p.symbols.list.at(l.guard).macro != none)) return;
        l.seen = true;
        l.once = once;
        try p.enter(f.path, f.file, loc, f.system, f.dir);
    }

    /// Behind `@`: `import A;` reads the header `<A/A.h>`, `import A.B;` `<A/B.h>`. Otherwise `t` goes on.
    fn moduleImport(p: *Preprocessor, at: Token, t: Token) Error!void {
        if (t.kind != .ident or !std.mem.eql(u8, p.symbols.text(t.sym), "import")) {
            try p.emit(at);
            return p.emit(t);
        }
        var first: Sym = none;
        var last: Sym = none;
        while (true) {
            const x = try p.expanded();
            if (x.kind != .ident) return p.log.fail(x.loc, "the name of a module is expected here", none);
            if (first == none) first = x.sym;
            last = x.sym;
            const y = try p.expanded();
            if (y.kind == .semi) break;
            if (y.kind != .dot) return p.log.fail(y.loc, "';' is expected here", none);
        }
        // Those of the system that are no frameworks.
        const headers = [_][2][]const u8{ .{ "Dispatch", "dispatch/dispatch.h" }, .{ "ObjectiveC", "objc/NSObject.h" }, .{ "XPC", "xpc/xpc.h" } };
        var n: usize = 0;
        for (headers) |s| {
            if (first == last and std.mem.eql(u8, s[0], p.symbols.text(first))) try p.put(&n, s[1]);
        }
        if (n == 0) {
            try p.put(&n, p.symbols.text(first));
            try p.put(&n, "/");
            try p.put(&n, p.symbols.text(last));
            try p.put(&n, ".h");
        }
        const name = try p.symbols.intern(p.text_buf[0..n]);
        const f = try p.search(name, false, false) orelse return p.log.fail(at.loc, "file '{s}' not found", name);
        return p.enterFound(f, at.loc, true);
    }

    // ---- directives ----

    fn finishLine(p: *Preprocessor) void {
        if (!p.in_directive) return;
        p.in_directive = false;
        p.top().lexer.endLine();
    }

    /// The rest of the line, expanded, onto `args`. `in_condition`: `defined` is replaced by 0 or 1.
    fn restExpanded(p: *Preprocessor, in_condition: bool) Error!void {
        while (true) {
            var t = try p.expanded();
            if (t.kind == .newline or t.kind == .eof) break;
            if (in_condition and t.kind == .ident and t.sym == p.y.defined) {
                var x = try p.raw();
                const paren = x.kind == .l_paren;
                if (paren) x = try p.raw();
                if (x.kind != .ident) return p.log.fail(t.loc, "'defined' needs a name", none);
                if (paren and (try p.raw()).kind != .r_paren) return p.log.fail(t.loc, "'defined' has no ')'", none);
                t = try p.numberToken(t, @intFromBool(p.symbols.list.at(x.sym).macro != none));
            }
            _ = try p.args.add(t);
        }
    }

    const Directive = enum {
        define,
        undef,
        include,
        include_next,
        import,
        embed,
        @"if",
        ifdef,
        ifndef,
        elif,
        elifdef,
        elifndef,
        @"else",
        endif,
        line,
        @"error",
        warning,
        pragma,
        ident,
        sccs,
        /// Only in the text in front of the source: `-imacros "file"`.
        __imacros,
    };

    fn directive(p: *Preprocessor, hash: Token) Error!void {
        const o = p.top();
        o.lexer.directive = true;
        p.in_directive = true;
        const file = p.nopen;
        errdefer {
            // Go on with the next line, unless the file was left.
            while (p.contexts.len != 0 and p.in_directive) p.pop();
            if (p.nopen == file) p.finishLine();
        }
        const word = try p.lexed();
        if (word.kind == .newline or word.kind == .eof) return p.finishLine();
        const which: ?Directive = if (word.kind == .ident) std.meta.stringToEnum(Directive, p.symbols.text(word.sym)) else null;
        const own = which != .__imacros or (p.topFile().from == none and p.nopen == 2);
        const d = (if (own) which else null) orelse {
            // A comment.
            if (p.options.assembly) return p.finishLine();
            // `# 12 "file"` as compilers write it is a #line.
            if (word.kind == .number and p.live()) try p.lineDirective(word) else if (p.live()) {
                return p.log.fail(hash.loc, "unknown directive '#{s}'", word.sym);
            }
            return p.finishLine();
        };
        // A guard is an #ifndef before everything else, and nothing follows its #endif.
        const was_blank = o.guard_state == 0;
        if (o.guard_state != 1) o.guard_state = 3;
        switch (d) {
            .@"if", .ifdef, .ifndef => {
                if (!p.live()) {
                    _ = try p.conds.add(.{ .taken = true, .active = false, .dead = true, .loc = hash.loc });
                    return p.finishLine();
                }
                var yes = false;
                if (d == .@"if") {
                    yes = try p.condition(hash.loc);
                } else {
                    const name = try p.macroName();
                    yes = (p.symbols.list.at(name).macro != none) == (d == .ifdef);
                    if (d == .ifndef and was_blank and p.conds.len == o.conds) {
                        o.guard_state = 1;
                        o.guard = name;
                    }
                }
                _ = try p.conds.add(.{ .taken = yes, .active = yes, .dead = false, .loc = hash.loc });
                return p.finishLine();
            },
            .elif, .elifdef, .elifndef, .@"else", .endif => {
                if (p.conds.len <= o.conds) return p.log.fail(hash.loc, "'#{s}' without #if", word.sym);
                const c = p.conds.at(p.conds.len - 1);
                const outer = p.conds.len - 1 == o.conds;
                if (d == .endif) {
                    p.conds.len -= 1;
                    if (outer and o.guard_state == 1) o.guard_state = 2;
                    return p.finishLine();
                }
                if (outer) o.guard_state = 3;
                if (c.seen_else) return p.log.fail(hash.loc, "'#{s}' after #else", word.sym);
                if (d == .@"else") c.seen_else = true;
                if (c.dead) return p.finishLine();
                if (c.taken) {
                    c.active = false;
                    return p.finishLine();
                }
                var yes = true;
                if (d == .elif) {
                    // The condition is read as live text.
                    c.active = true;
                    yes = try p.condition(hash.loc);
                } else if (d != .@"else") yes = (p.symbols.list.at(try p.macroName()).macro != none) == (d == .elifdef);
                c.active = yes;
                c.taken = yes;
                return p.finishLine();
            },
            else => if (!p.live()) return p.finishLine(),
        }
        switch (d) {
            .define => try p.define(),
            .undef => {
                const name = try p.macroName();
                p.symbols.list.at(name).macro = none;
                if (p.options.events) _ = try p.events.add(.{ .at = p.out.len, .macro = none, .name = name, .loc = hash.loc });
            },
            .__imacros => {
                const before = p.nopen;
                try p.include(hash, d);
                if (p.nopen > before) p.mute = p.nopen;
                return;
            },
            .include, .include_next, .import => {
                return p.include(hash, d);
            },
            .embed => try p.embed(hash),
            .line => {
                const at = p.args.len;
                defer p.args.len = at;
                try p.restExpanded(false);
                if (p.args.len == at) return p.log.fail(hash.loc, "#line needs a number", none);
                try p.setLine(p.args.from(at), hash.loc);
            },
            .@"error", .warning => {
                const text = std.mem.trim(u8, o.lexer.restOfLine(), " \t\r");
                const s = try p.symbols.intern(text);
                if (d == .@"error") return p.log.fail(hash.loc, "#error {s}", s);
                p.log.note(.warning, hash.loc, "#warning {s}", s);
            },
            .pragma => {
                const text = std.mem.trim(u8, o.lexer.restOfLine(), " \t\r");
                var words: lex.Lexer = .init(text);
                const w = wordOf(&words);
                // Macros count in those that are for the linker.
                const macros = p.options.features.msvc and (std.mem.eql(u8, w, "comment") or std.mem.eql(u8, w, "detect_mismatch"));
                const s = if (macros) try p.restAsText() else try p.symbols.intern(text);
                const t = try p.pragma(p.symbols.text(s), hash);
                p.finishLine();
                if (t) |x| try p.emit(x);
            },
            .ident, .sccs => {},
            else => unreachable,
        }
        p.finishLine();
    }

    fn lineDirective(p: *Preprocessor, first: Token) Error!void {
        const at = p.args.len;
        defer p.args.len = at;
        _ = try p.args.add(first);
        try p.restExpanded(false);
        try p.setLine(p.args.from(at), first.loc);
    }

    fn setLine(p: *Preprocessor, ts: []const Token, loc: u32) Error!void {
        const n = std.fmt.parseInt(i32, p.spelled(ts[0]), 10) catch return p.log.fail(loc, "#line needs a number", none);
        const f = p.topFile();
        // What is before stays as it was only for positions already turned into lines.
        const real: i64 = @intCast(std.mem.count(u8, f.src[0..@min(loc - f.base, f.src.len)], "\n") + 2);
        f.line_delta = @intCast(@as(i64, n) - real);
        if (ts.len > 1 and ts[1].kind == .string_lit) {
            const s = p.symbols.text(ts[1].sym);
            f.name = try p.symbols.intern(s[1 .. s.len - 1]);
        }
        _ = try p.line_marks.add(.{ .loc = p.here(), .delta = f.line_delta, .name = f.name });
    }

    fn macroName(p: *Preprocessor) Error!Sym {
        const t = try p.lexed();
        if (t.kind != .ident) return p.log.fail(t.loc, "a macro's name is expected here", none);
        if (t.sym == p.y.defined) return p.log.fail(t.loc, "'defined' is no macro name", none);
        return t.sym;
    }

    fn define(p: *Preprocessor) Error!void {
        const name = try p.macroName();
        var m: Macro = .{ .name = name, .loc = p.here(), .body = p.bodies.len };
        var params: [max_args]Sym = undefined;
        var t = try p.lexed();
        if (t.kind == .l_paren and !t.flags.space) {
            m.func = true;
            t = try p.lexed();
            while (t.kind != .r_paren) {
                if (m.params == max_args - 1 or m.variadic) return p.log.fail(t.loc, "bad parameter list of macro '{s}'", name);
                if (t.kind == .ellipsis) {
                    params[m.params] = p.y.va_args;
                    m.variadic = true;
                } else if (t.kind == .ident) {
                    params[m.params] = t.sym;
                } else return p.log.fail(t.loc, "bad parameter list of macro '{s}'", name);
                m.params += 1;
                t = try p.lexed();
                // GNU: `name...`
                if (t.kind == .ellipsis and !m.variadic) {
                    m.variadic = true;
                    t = try p.lexed();
                }
                if (t.kind == .comma) {
                    t = try p.lexed();
                    if (t.kind == .r_paren) return p.log.fail(t.loc, "bad parameter list of macro '{s}'", name);
                } else if (t.kind != .r_paren) return p.log.fail(t.loc, "bad parameter list of macro '{s}'", name);
            }
            t = try p.lexed();
        }
        errdefer p.bodies.len = m.body;
        if (p.options.features.keep) m.names = try p.param_names.addAll(params[0..m.params]);
        var hash = false;
        while (t.kind != .newline and t.kind != .eof) : (t = try p.lexed()) {
            t.flags.bol = false;
            try p.keepComment(m.body, t.kind);
            if (m.func and t.kind == .ident) {
                for (params[0..m.params], 0..) |x, k| if (x == t.sym) {
                    t.kind = .macro_param;
                    t.sym = @intCast(k);
                    t.flags.stringize = hash;
                    if (hash) {
                        // The # goes.
                        t.flags.space = p.bodies.at(p.bodies.len - 1).flags.space;
                        p.bodies.len -= 1;
                    }
                    break;
                };
            }
            if (hash and t.kind != .macro_param and !p.options.assembly) return p.log.fail(t.loc, "'#' must stand before a parameter in macro '{s}'", name);
            hash = m.func and t.kind == .hash;
            _ = try p.bodies.add(t);
        }
        if (hash and !p.options.assembly) return p.log.fail(t.loc, "'#' must stand before a parameter in macro '{s}'", name);
        try p.keepComment(m.body, .newline);
        const body = p.bodies.from(m.body);
        m.body_len = @intCast(body.len);
        if (body.len != 0) {
            body[0].flags.space = false;
            if (body[0].kind == .hash_hash or body[body.len - 1].kind == .hash_hash) return p.log.fail(m.loc, "'##' cannot be first or last in macro '{s}'", name);
        }
        for (body, 0..) |*x, k| {
            if (x.kind == .hash_hash) {
                x.flags.raw = true;
                if (body[k - 1].kind == .macro_param) body[k - 1].flags.raw = true;
                if (body[k + 1].kind == .macro_param) body[k + 1].flags.raw = true;
            }
            if (x.kind == .ident and x.sym == p.y.va_opt) {
                if (!m.variadic or k + 1 >= body.len or body[k + 1].kind != .l_paren or vaOptEnd(body, k) == body.len) {
                    return p.log.fail(m.loc, "bad __VA_OPT__ in macro '{s}'", name);
                }
            }
        }
        if (!m.func) for (body) |x| {
            if (x.kind == .hash_hash) return p.pasteInObject(m, name);
        };
        const e = p.symbols.list.at(name);
        if (e.macro != none) {
            const old = p.macros.at(e.macro);
            if (old.special != .no) return p.log.fail(m.loc, "macro '{s}' cannot be redefined", name);
            if (!p.sameMacro(old.*, m) and !p.topFile().system) p.log.note(.warning, m.loc, "macro '{s}' redefined", name);
        }
        e.macro = try p.macros.add(m);
        try p.defined(e.macro);
    }
    fn defined(p: *Preprocessor, m: u32) Error!void {
        const x = p.macros.at(m);
        if (p.options.events) _ = try p.events.add(.{ .at = p.out.len, .macro = m, .name = x.name, .loc = x.loc });
    }

    /// The macro that is defined at the end under the name of `m`, one of `macros`.
    pub fn current(p: *const Preprocessor, name: Sym) ?*const Macro {
        const m = p.symbols.list.at(name).macro;
        return if (m == none) null else p.macros.at(m);
    }
    /// What it is replaced with.
    pub fn bodyOf(p: *const Preprocessor, m: *const Macro) []const Token {
        return p.bodies.items[m.body..][0..m.body_len];
    }
    /// With `Options.keep`. The last is `__VA_ARGS__` or its own name for that if `variadic`.
    pub fn paramNames(p: *const Preprocessor, m: *const Macro) []const Sym {
        return p.param_names.items[m.names..][0..m.params];
    }

    /// An object-like macro with `##`: joined once, here.
    fn pasteInObject(p: *Preprocessor, m: Macro, name: Sym) Error!void {
        const at = p.work.len;
        defer p.work.len = at;
        const argv: [max_args]Arg = undefined;
        p.defining = true;
        defer p.defining = false;
        try p.replace(p.bodies.items[m.body..][0..m.body_len], &argv, 0, .{ .kind = .ident, .sym = name, .loc = m.loc });
        const r = p.work.from(at);
        @memcpy(p.bodies.items[m.body..][0..r.len], r);
        p.bodies.len = m.body + @as(u32, @intCast(r.len));
        var x = m;
        x.body_len = @intCast(r.len);
        const m2 = try p.macros.add(x);
        p.symbols.list.at(name).macro = m2;
        try p.defined(m2);
    }

    fn sameMacro(p: *const Preprocessor, a: Macro, b: Macro) bool {
        if (a.func != b.func or a.params != b.params or a.variadic != b.variadic or a.body_len != b.body_len) return false;
        for (p.bodies.items[a.body..][0..a.body_len], p.bodies.items[b.body..][0..b.body_len]) |x, y| {
            if (x.kind != y.kind or x.sym != y.sym or x.flags.stringize != y.flags.stringize) return false;
        }
        return true;
    }

    /// A pragma the parser must see becomes a token.
    fn pragma(p: *Preprocessor, text: []const u8, at: Token) Error!?Token {
        var l: lex.Lexer = .init(text);
        const first = wordOf(&l);
        const eql = std.mem.eql;
        if (eql(u8, first, "once")) {
            p.loaded.at(p.symbols.list.at(p.topFile().path).file).once = true;
            return null;
        }
        if (eql(u8, first, "push_macro") or eql(u8, first, "pop_macro")) {
            _ = l.next();
            const s = l.next();
            const quoted = text[s.start..s.end];
            if (s.kind != .string_lit or quoted.len < 3) return p.log.fail(at.loc, "#pragma {s} needs (\"name\")", try p.symbols.intern(first));
            const name = try p.symbols.intern(quoted[1 .. quoted.len - 1]);
            const e = p.symbols.list.at(name);
            if (first[1] == 'u') {
                _ = try p.saved.add(.{ name, e.macro });
                return null;
            }
            var i = p.saved.len;
            while (i > 0) {
                i -= 1;
                if (p.saved.at(i)[0] != name) continue;
                e.macro = p.saved.at(i)[1];
                const rest = p.saved.from(i);
                std.mem.copyForwards([2]u32, rest[0 .. rest.len - 1], rest[1..]);
                p.saved.len -= 1;
                break;
            }
            return null;
        }
        if (p.options.loose) return try p.pragmaToken(text, at);
        if (pragmas.reaches(text)) return try p.pragmaToken(text, at);
        if (eql(u8, first, "GCC") or eql(u8, first, "clang")) {
            const second = wordOf(&l);
            if (eql(u8, second, "fp") and std.mem.find(u8, text, "contract") != null and std.mem.find(u8, text, "off") != null) p.no_contract = true;
            if (eql(u8, second, "system_header")) {
                p.topFile().system = true;
                return null;
            }
            if (eql(u8, second, "poison")) return p.log.fail(at.loc, "#pragma {s} poison is not supported", try p.symbols.intern(first));
            if (eql(u8, second, "error")) return p.log.fail(at.loc, "#pragma {s}", try p.symbols.intern(text));
            if (eql(u8, second, "visibility") or eql(u8, second, "attribute")) return try p.pragmaToken(text, at);
            if (eql(u8, second, "diagnostic")) {
                const what = wordOf(&l);
                const s = l.next();
                try p.warnings.pragma(what, if (s.kind == .string_lit and s.end - s.start > 2) text[s.start + 1 .. s.end - 1] else "", p.out.len);
                return null;
            }
            // Optimize hints, loop, unroll, ivdep, assume_nonnull ...
            return null;
        }
        if (eql(u8, first, "sig")) return if (try pp_modules.pragma(p, text)) try p.pragmaToken(text, at) else null;
        if (eql(u8, first, "STDC")) {
            if (eql(u8, wordOf(&l), "FP_CONTRACT") and !eql(u8, wordOf(&l), "ON")) p.no_contract = true;
            return null;
        }
        if (eql(u8, first, "comment") or eql(u8, first, "detect_mismatch")) {
            if (p.options.features.msvc) try p.linkerOption(&l, first[0] == 'd', at.loc);
            return null;
        }
        if (eql(u8, first, "pack")) return try p.pragmaToken(try p.packText(text), at);
        // They put what follows elsewhere, or change the classes that follow.
        if (p.options.features.msvc) for ([_][]const u8{ "data_seg", "bss_seg", "const_seg", "code_seg", "vtordisp", "pointers_to_members", "component" }) |w| {
            if (eql(u8, first, w)) return try p.pragmaToken(text, at);
        };
        for ([_][]const u8{ "weak", "redefine_extname", "section", "init_seg" }) |w| {
            if (eql(u8, first, w)) return try p.pragmaToken(text, at);
        }
        // As the standard says, an unknown pragma does nothing.
        return null;
    }

    /// The rest of the line, expanded, as text.
    fn restAsText(p: *Preprocessor) Error!Sym {
        const at = p.args.len;
        defer p.args.len = at;
        try p.restExpanded(false);
        var n: usize = 0;
        for (p.args.from(at)) |t| {
            if (n != 0) try p.put(&n, " ");
            try p.put(&n, p.spelled(t));
        }
        return p.symbols.intern(p.text_buf[0..n]);
    }

    /// `(lib, "name")`, `(linker, "options")` and, if `mismatch`, `("name", "value")`: `l` is at the
    /// parenthesis.
    fn linkerOption(p: *Preprocessor, l: *lex.Lexer, mismatch: bool, loc: u32) Error!void {
        if (l.next().kind != .l_paren) return p.log.fail(loc, "'(' is expected behind this pragma's name", none);
        var n: usize = 0;
        const quoted = mismatch or blk: {
            const what = wordOf(l);
            const lib = std.mem.eql(u8, what, "lib");
            // The others are only for people who look into the file.
            if (!lib and !std.mem.eql(u8, what, "linker")) return;
            if (l.next().kind != .comma) return p.log.fail(loc, "#pragma comment needs a string here", none);
            if (lib) try p.put(&n, "/DEFAULTLIB:");
            break :blk lib;
        };
        if (mismatch) try p.put(&n, "/FAILIFMISMATCH:");
        if (quoted) try p.put(&n, "\"");
        const start = n;
        const last = try p.joined(l, &n, loc);
        if (mismatch) {
            if (last != .comma) return p.log.fail(loc, "#pragma detect_mismatch needs two strings", none);
            try p.put(&n, "=");
            if (try p.joined(l, &n, loc) != .r_paren) return p.log.fail(loc, "')' is expected at the end of this pragma", none);
        } else if (last != .r_paren) return p.log.fail(loc, "')' is expected at the end of this pragma", none);
        if (n == start) return;
        if (quoted) try p.put(&n, "\"");
        const s = try p.symbols.intern(p.text_buf[0..n]);
        for (p.for_linker.slice()) |x| if (x == s) return;
        _ = try p.for_linker.add(s);
    }

    /// The strings here as one. Gives what follows them.
    fn joined(p: *Preprocessor, l: *lex.Lexer, n: *usize, loc: u32) Error!lex.Kind {
        var any = false;
        while (true) {
            const t = l.next();
            if (t.kind != .string_lit or l.src[t.start] != '"' or l.problem != .none) {
                if (!any) return p.log.fail(loc, "a string is expected in this pragma", none);
                return t.kind;
            }
            any = true;
            const s = l.src[t.start + 1 .. t.end - 1];
            var i: usize = 0;
            while (i < s.len) : (i += 1) {
                // Single ones are often left in paths.
                if (s[i] == '\\' and i + 1 < s.len and (s[i + 1] == '\\' or s[i + 1] == '"')) i += 1;
                try p.put(n, s[i .. i + 1]);
            }
        }
    }

    /// The numbers in `pack(push, N)` can be macros.
    fn packText(p: *Preprocessor, text: []const u8) Error![]const u8 {
        var l: lex.Lexer = .init(text);
        var n: usize = 0;
        var changed = false;
        while (true) {
            const r = l.next();
            if (r.kind == .eof or r.kind == .newline) break;
            var word = text[r.start..r.end];
            // A macro can be another one; those that name each other end somewhere.
            var steps: u32 = 0;
            while (steps < 16 and word.len != 0 and lex.isIdentStart(word[0])) : (steps += 1) {
                const e = p.symbols.list.at(try p.symbols.intern(word));
                if (e.macro == none) break;
                const m = p.macros.at(e.macro);
                if (m.special != .no or m.func or m.body_len != 1) break;
                word = p.spelled(p.bodies.items[m.body]);
                changed = true;
            }
            if (n != 0) try p.put(&n, " ");
            try p.put(&n, word);
        }
        return if (changed) p.symbols.text(try p.symbols.intern(p.text_buf[0..n])) else text;
    }

    fn wordOf(l: *lex.Lexer) []const u8 {
        const t = l.next();
        return if (t.kind == .ident) l.src[t.start..t.end] else "";
    }

    fn pragmaToken(p: *Preprocessor, text: []const u8, at: Token) Error!Token {
        return .{ .kind = .pragma, .flags = at.flags, .sym = try p.symbols.intern(text), .loc = at.loc };
    }

    // ---- #if ----

    const Value = struct { v: u64, unsigned: bool = false };

    fn condition(p: *Preprocessor, loc: u32) Error!bool {
        const at = p.args.len;
        defer p.args.len = at;
        try p.restExpanded(true);
        var i = at;
        const v = try p.conditional(&i, loc, true);
        if (i != p.args.len) return p.log.fail(loc, "unexpected text after the condition", none);
        return v.v != 0;
    }

    fn token(p: *const Preprocessor, i: u32) Kind {
        return if (i < p.args.len) p.args.at(i).kind else .newline;
    }

    /// `active`: false in an operand that is not evaluated.
    fn conditional(p: *Preprocessor, i: *u32, loc: u32, active: bool) Error!Value {
        const c = try p.binary(i, loc, 0, active);
        if (p.token(i.*) != .question) return c;
        i.* += 1;
        const x = try p.conditional(i, loc, active and c.v != 0);
        if (p.token(i.*) != .colon) return p.log.fail(loc, "'?' without ':' in the condition", none);
        i.* += 1;
        const y = try p.conditional(i, loc, active and c.v == 0);
        return .{ .v = if (c.v != 0) x.v else y.v, .unsigned = x.unsigned or y.unsigned };
    }

    fn level(k: Kind) u8 {
        return switch (k) {
            .pipe_pipe => 1,
            .amp_amp => 2,
            .pipe => 3,
            .caret => 4,
            .amp => 5,
            .equal_equal, .bang_equal => 6,
            .less, .greater, .less_equal, .greater_equal => 7,
            .less_less, .greater_greater => 8,
            .plus, .minus => 9,
            .star, .slash, .percent => 10,
            else => 0,
        };
    }

    fn binary(p: *Preprocessor, i: *u32, loc: u32, min: u8, active: bool) Error!Value {
        var x = try p.unary(i, loc, active);
        while (true) {
            const op = p.token(i.*);
            const l = level(op);
            if (l == 0 or l <= min) return x;
            i.* += 1;
            const go = active and !(op == .pipe_pipe and x.v != 0) and !(op == .amp_amp and x.v == 0);
            const y = try p.binary(i, loc, l, go);
            const uns = x.unsigned or y.unsigned;
            const sx: i64 = @bitCast(x.v);
            const sy: i64 = @bitCast(y.v);
            var r: Value = .{ .v = 0, .unsigned = uns };
            switch (op) {
                .pipe_pipe, .amp_amp, .equal_equal, .bang_equal, .less, .greater, .less_equal, .greater_equal => {
                    r.unsigned = false;
                    r.v = @intFromBool(switch (op) {
                        .pipe_pipe => x.v != 0 or y.v != 0,
                        .amp_amp => x.v != 0 and y.v != 0,
                        .equal_equal => x.v == y.v,
                        .bang_equal => x.v != y.v,
                        .less => if (uns) x.v < y.v else sx < sy,
                        .greater => if (uns) x.v > y.v else sx > sy,
                        .less_equal => if (uns) x.v <= y.v else sx <= sy,
                        else => if (uns) x.v >= y.v else sx >= sy,
                    });
                },
                .pipe => r.v = x.v | y.v,
                .caret => r.v = x.v ^ y.v,
                .amp => r.v = x.v & y.v,
                .plus => r.v = x.v +% y.v,
                .minus => r.v = x.v -% y.v,
                .star => r.v = x.v *% y.v,
                .less_less, .greater_greater => {
                    r.unsigned = x.unsigned;
                    const n: u6 = @truncate(y.v);
                    r.v = if (op == .less_less) x.v << n else if (x.unsigned) x.v >> n else @bitCast(sx >> n);
                },
                .slash, .percent => {
                    if (y.v == 0) {
                        if (go) return p.log.fail(loc, "division by zero in the condition", none);
                    } else if (uns) {
                        r.v = if (op == .slash) x.v / y.v else x.v % y.v;
                    } else if (sy == -1) {
                        r.v = if (op == .slash) 0 -% x.v else 0;
                    } else r.v = @bitCast(if (op == .slash) @divTrunc(sx, sy) else @rem(sx, sy));
                },
                else => unreachable,
            }
            x = r;
        }
    }

    fn unary(p: *Preprocessor, i: *u32, loc: u32, active: bool) Error!Value {
        const k = p.token(i.*);
        const at = i.*;
        i.* += 1;
        switch (k) {
            .plus => return p.unary(i, loc, active),
            .minus => {
                const x = try p.unary(i, loc, active);
                return .{ .v = 0 -% x.v, .unsigned = x.unsigned };
            },
            .tilde => {
                const x = try p.unary(i, loc, active);
                return .{ .v = ~x.v, .unsigned = x.unsigned };
            },
            .bang => return .{ .v = @intFromBool((try p.unary(i, loc, active)).v == 0) },
            .l_paren => {
                const x = try p.conditional(i, loc, active);
                if (p.token(i.*) != .r_paren) return p.log.fail(loc, "')' is missing in the condition", none);
                i.* += 1;
                return x;
            },
            .number => {
                const n = literal.number(p.symbols.text(p.args.at(at).sym), 64) catch return p.log.fail(loc, "bad number '{s}' in the condition", p.args.at(at).sym);
                const bits = if (p.options.features.msvc) literal.withBits(n.suffix) else null;
                const precise = if (bits) |x| x.unsigned else if (p.options.features.c) literal.bitPrecise(n.suffix) else null;
                if (n.float or (n.suffix.len != 0 and precise == null) or n.int > std.math.maxInt(u64)) return p.log.fail(loc, "bad number '{s}' in the condition", p.args.at(at).sym);
                const v: u64 = @intCast(n.int);
                return .{ .v = v, .unsigned = n.unsigned or (precise orelse false) or (v >> 63) != 0 };
            },
            .char_lit => {
                const t = literal.split(p.symbols.text(p.args.at(at).sym)) catch return p.log.fail(loc, "bad character in the condition", none);
                var multi = false;
                var odd = false;
                const v = literal.character(t, 4, &multi, &odd) catch return p.log.fail(loc, "bad character in the condition", none);
                if (t.encoding == .char and !multi and v >= 0x80 and !p.options.features.char_unsigned) return .{ .v = @as(u64, v) | 0xffff_ffff_ffff_ff00 };
                return .{ .v = v };
            },
            .ident => {
                // `true` is 1; every other name that is left is 0.
                const name = p.args.at(at).sym;
                if (p.symbols.list.at(name).kind == .kw_true) return .{ .v = 1 };
                if (p.token(i.*) == .l_paren) return p.log.fail(loc, "'{s}' is no macro that takes arguments", name);
                return .{ .v = 0 };
            },
            else => return p.log.fail(loc, "a value is missing in the condition", none),
        }
    }
};
