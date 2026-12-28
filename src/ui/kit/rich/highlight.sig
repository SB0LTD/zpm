//! Colours for source code, one line at a time.
//!
//! `line(lang, state, text, out)` returns the tokens of one line and the
//! state for the next one, so a growing code block is coloured line by line
//! and any line can be coloured alone from its stored state. Tokens are in
//! order and do not overlap; what lies between them is plain text.
//!
//! These are scanners, not parsers: they know comments, strings, numbers,
//! words and a few shapes per language. A wrong guess costs a colour, never
//! text.
const std = @import("std");

pub const Kind = enum(u8) {
    plain,
    keyword,
    type_name,
    function,
    string,
    escape,
    number,
    constant,
    comment,
    operator,
    punctuation,
    preprocessor,
    builtin,
    variable,
    /// Keys, attributes, properties.
    property,
    tag,
    heading,
    inserted,
    deleted,
};

pub const Token = struct { start: u32, end: u32, kind: Kind };

const Mode = enum(u8) {
    code,
    block_comment,
    /// Triple quotes; `ch` is the quote.
    triple,
    /// Raw text closed by a mark that `hash` describes.
    raw,
    template,
    /// Inside `<tag ...` of HTML, XML or JSX.
    tag,
    fence,
    /// Everything up to a closing mark (HTML comment, CDATA).
    markup_comment,
    heredoc,
    continued,
};
const Host = enum(u8) { none, script, style, php_text };

/// What one line hands to the next. Compare with `eql`.
pub const State = struct {
    mode: Mode = .code,
    host: Host = .none,
    ch: u8 = 0,
    depth: u8 = 0,
    /// Template and JSX braces: the nesting level, four bits of open braces
    /// for each, and one bit saying whether it returns to a tag.
    level: u8 = 0,
    tags: u8 = 0,
    braces: u32 = 0,
    hash: u32 = 0,

    pub fn eql(a: State, b: State) bool {
        return std.meta.eql(a, b);
    }
};

pub const Result = struct {
    count: usize,
    state: State,
    /// `out` was too small; the rest of the line is plain.
    full: bool,
};

pub const Lang = enum(u8) {
    plain,
    zig,
    c,
    cpp,
    csharp,
    java,
    javascript,
    typescript,
    jsx,
    tsx,
    python,
    rust,
    go,
    swift,
    kotlin,
    php,
    ruby,
    lua,
    sql,
    json,
    yaml,
    toml,
    ini,
    html,
    css,
    xml,
    markdown,
    shell,
    powershell,
    batch,
    dockerfile,
    diff,
    makefile,
    r,
    dart,
    scala,
    perl,
    latex,

    /// Name shown in a code block's header.
    pub fn label(l: Lang) []const u8 {
        return names[@backingInt(l)][0];
    }
    /// File name ending for a download.
    pub fn extension(l: Lang) []const u8 {
        return names[@backingInt(l)][1];
    }
};

const names = [_][2][]const u8{
    .{ "Text", "txt" },              .{ "Zig", "zig" },       .{ "C", "c" },           .{ "C++", "cpp" },        .{ "C#", "cs" },
    .{ "Java", "java" },             .{ "JavaScript", "js" }, .{ "TypeScript", "ts" }, .{ "JSX", "jsx" },        .{ "TSX", "tsx" },
    .{ "Python", "py" },             .{ "Rust", "rs" },       .{ "Go", "go" },         .{ "Swift", "swift" },    .{ "Kotlin", "kt" },
    .{ "PHP", "php" },               .{ "Ruby", "rb" },       .{ "Lua", "lua" },       .{ "SQL", "sql" },        .{ "JSON", "json" },
    .{ "YAML", "yaml" },             .{ "TOML", "toml" },     .{ "INI", "ini" },       .{ "HTML", "html" },      .{ "CSS", "css" },
    .{ "XML", "xml" },               .{ "Markdown", "md" },   .{ "Shell", "sh" },      .{ "PowerShell", "ps1" }, .{ "Batch", "bat" },
    .{ "Dockerfile", "dockerfile" }, .{ "Diff", "diff" },     .{ "Makefile", "mk" },   .{ "R", "r" },            .{ "Dart", "dart" },
    .{ "Scala", "scala" },           .{ "Perl", "pl" },       .{ "LaTeX", "tex" },
};

const aliases = std.StaticStringMap(Lang).initComptime(.{
    .{ "zig", .zig },                  .{ "sig", .zig },        .{ "zon", .zig },         .{ "c", .c },                   .{ "h", .c },
    .{ "cpp", .cpp },                  .{ "c++", .cpp },        .{ "cc", .cpp },          .{ "cxx", .cpp },               .{ "hpp", .cpp },
    .{ "cuda", .cpp },                 .{ "arduino", .cpp },    .{ "glsl", .c },          .{ "hlsl", .c },                .{ "objc", .c },
    .{ "objective-c", .c },            .{ "opencl", .c },       .{ "metal", .cpp },       .{ "wgsl", .rust },             .{ "csharp", .csharp },
    .{ "cs", .csharp },                .{ "c#", .csharp },      .{ "java", .java },       .{ "groovy", .java },           .{ "gradle", .java },
    .{ "javascript", .javascript },    .{ "js", .javascript },  .{ "mjs", .javascript },  .{ "cjs", .javascript },        .{ "node", .javascript },
    .{ "typescript", .typescript },    .{ "ts", .typescript },  .{ "mts", .typescript },  .{ "jsx", .jsx },               .{ "tsx", .tsx },
    .{ "python", .python },            .{ "py", .python },      .{ "python3", .python },  .{ "py3", .python },            .{ "ipython", .python },
    .{ "rust", .rust },                .{ "rs", .rust },        .{ "go", .go },           .{ "golang", .go },             .{ "swift", .swift },
    .{ "kotlin", .kotlin },            .{ "kt", .kotlin },      .{ "kts", .kotlin },      .{ "php", .php },               .{ "ruby", .ruby },
    .{ "rb", .ruby },                  .{ "lua", .lua },        .{ "luau", .lua },        .{ "sql", .sql },               .{ "mysql", .sql },
    .{ "postgresql", .sql },           .{ "postgres", .sql },   .{ "plsql", .sql },       .{ "tsql", .sql },              .{ "sqlite", .sql },
    .{ "json", .json },                .{ "jsonc", .json },     .{ "json5", .json },      .{ "jsonl", .json },            .{ "ndjson", .json },
    .{ "yaml", .yaml },                .{ "yml", .yaml },       .{ "toml", .toml },       .{ "ini", .ini },               .{ "cfg", .ini },
    .{ "conf", .ini },                 .{ "properties", .ini }, .{ "env", .ini },         .{ "dotenv", .ini },            .{ "editorconfig", .ini },
    .{ "html", .html },                .{ "htm", .html },       .{ "vue", .html },        .{ "svelte", .html },           .{ "xhtml", .html },
    .{ "css", .css },                  .{ "scss", .css },       .{ "less", .css },        .{ "sass", .css },              .{ "xml", .xml },
    .{ "svg", .xml },                  .{ "xaml", .xml },       .{ "plist", .xml },       .{ "xsd", .xml },               .{ "csproj", .xml },
    .{ "markdown", .markdown },        .{ "md", .markdown },    .{ "mdx", .markdown },    .{ "shell", .shell },           .{ "sh", .shell },
    .{ "bash", .shell },               .{ "zsh", .shell },      .{ "fish", .shell },      .{ "console", .shell },         .{ "terminal", .shell },
    .{ "powershell", .powershell },    .{ "ps1", .powershell }, .{ "pwsh", .powershell }, .{ "ps", .powershell },         .{ "batch", .batch },
    .{ "bat", .batch },                .{ "cmd", .batch },      .{ "dos", .batch },       .{ "dockerfile", .dockerfile }, .{ "docker", .dockerfile },
    .{ "containerfile", .dockerfile }, .{ "diff", .diff },      .{ "patch", .diff },      .{ "makefile", .makefile },     .{ "make", .makefile },
    .{ "mk", .makefile },              .{ "cmake", .shell },    .{ "r", .r },             .{ "dart", .dart },             .{ "scala", .scala },
    .{ "perl", .perl },                .{ "pl", .perl },        .{ "latex", .latex },     .{ "tex", .latex },
});

/// The language of a fence's first word, a file name or an extension.
/// Unknown names are `.plain`.
pub fn detect(name: []const u8) Lang {
    var n = name;
    if (std.mem.findScalar(u8, n, ':')) |at| n = n[0..at];
    if (std.mem.findLastAny(u8, n, "./\\")) |at| if (at + 1 < n.len) {
        n = n[at + 1 ..];
    };
    if (std.mem.startsWith(u8, n, "language-")) n = n[9..];
    var low: [24]u8 = undefined;
    if (n.len == 0 or n.len > low.len) return .plain;
    return aliases.get(loweredInto(&low, n)) orelse .plain;
}

// ── Languages that share the common scanner ──────────────────────────────

const Words = std.StaticStringMap(Kind);

fn words(comptime groups: anytype) Words {
    @setEvalBranchQuota(200_000);
    comptime var n = 0;
    inline for (groups) |g| {
        var it = std.mem.tokenizeScalar(u8, g[1], ' ');
        while (it.next()) |_| n += 1;
    }
    comptime var list: [n]struct { []const u8, Kind } = undefined;
    comptime var i = 0;
    inline for (groups) |g| {
        var it = std.mem.tokenizeScalar(u8, g[1], ' ');
        while (it.next()) |w| : (i += 1) list[i] = .{ w, g[0] };
    }
    const done = list;
    return .initComptime(done);
}

const Triple = enum { none, both, double };
const Raw = enum { none, rust, cpp, lua, csharp, python, swift };
const At = enum { none, attribute, builtin, variable };
const Hash = enum { none, comment, directive, attribute };

const Spec = struct {
    words: Words,
    line: []const []const u8 = &.{"//"},
    block: bool = true,
    nested: bool = false,
    nocase: bool = false,
    double: bool = true,
    single: bool = true,
    /// A quote inside a string is written twice instead of with a backslash.
    doubled: bool = false,
    backslash: bool = true,
    template: bool = false,
    raw_tick: bool = false,
    triple: Triple = .none,
    raw: Raw = .none,
    at: At = .none,
    hash: Hash = .none,
    dollar: bool = false,
    /// `$x` and `${x}` in double quotes.
    interpolate: bool = false,
    lifetimes: bool = false,
    regex: bool = false,
    jsx: bool = false,
    /// A capital letter starts a type.
    caps: bool = true,
    calls: bool = true,
    /// Characters besides letters, digits and `_` in a word.
    extra: []const u8 = "",
};

const c_words = "break case continue default do else enum extern for goto if inline register restrict return sizeof static struct switch typedef union volatile while _Alignas _Atomic _Generic _Noreturn _Static_assert _Thread_local const auto asm typeof";
const c_types = "void char short int long float double signed unsigned bool size_t ssize_t ptrdiff_t intptr_t uintptr_t int8_t int16_t int32_t int64_t uint8_t uint16_t uint32_t uint64_t FILE wchar_t vec2 vec3 vec4 mat4 float2 float3 float4 _Bool";
const js_words = "async await break case catch class const continue debugger default delete do else export extends finally for from function get if import in instanceof let new of return set static super switch this throw try typeof var void while with yield as";
const js_const = "true false null undefined NaN Infinity";
const js_builtin = "console window document globalThis process require module exports Math JSON Object Array Promise Map Set Symbol Error Date RegExp Number String Boolean";
const ts_extra = "abstract any asserts declare enum implements infer interface is keyof namespace never override private protected public readonly satisfies type unique unknown";

fn specOf(comptime lang: Lang) ?Spec {
    return switch (lang) {
        .zig => .{
            .words = words(.{
                .{ .keyword, "addrspace align allowzero and anyframe anytype asm break callconv catch comptime const continue defer else enum errdefer error export extern fn for if inline linksection noalias noinline nosuspend opaque or orelse packed pub resume return struct suspend switch test threadlocal try union unreachable usingnamespace var volatile while" },
                .{ .type_name, "bool void type anyerror anyopaque noreturn comptime_int comptime_float usize isize c_int c_uint c_long c_char f16 f32 f64 f80 f128 u8 i8 u16 i16 u32 i32 u64 i64 u128 i128 u1 u2 u3 u4 u5 u6 u7" },
                .{ .constant, "true false null undefined" },
            }),
            .block = false,
            .at = .builtin,
        },
        .c => .{ .words = words(.{ .{ .keyword, c_words }, .{ .type_name, c_types }, .{ .constant, "true false NULL nullptr" } }), .hash = .directive, .caps = false },
        .cpp => .{
            .words = words(.{
                .{ .keyword, c_words },
                .{ .keyword, "alignas alignof and catch class co_await co_return co_yield concept consteval constexpr constinit const_cast decltype delete dynamic_cast explicit final friend mutable namespace new noexcept not operator or override private protected public reinterpret_cast requires static_assert static_cast template this throw try typeid typename using virtual" },
                .{ .type_name, c_types },
                .{ .type_name, "string vector map unordered_map set pair tuple optional variant unique_ptr shared_ptr string_view span array" },
                .{ .constant, "true false NULL nullptr" },
            }),
            .hash = .directive,
            .raw = .cpp,
        },
        .csharp => .{
            .words = words(.{
                .{ .keyword, "abstract add alias as async await base break case catch checked class const continue default delegate do else enum event explicit extern finally fixed for foreach from get global goto if implicit in init interface internal is lock namespace new nameof not notnull operator or orderby out override params partial private protected public readonly record ref remove required return sealed select set sizeof stackalloc static struct switch this throw try typeof unchecked unsafe using value var virtual volatile when where while with yield" },
                .{ .type_name, "bool byte char decimal double dynamic float int long nint nuint object sbyte short string uint ulong ushort void" },
                .{ .constant, "true false null" },
            }),
            .hash = .directive,
            .raw = .csharp,
            .triple = .double,
        },
        .java => .{
            .words = words(.{
                .{ .keyword, "abstract assert break case catch class const continue default def do else enum extends final finally for goto if implements import in instanceof interface native new non-sealed package permits private protected public record return sealed static strictfp super switch synchronized this throw throws transient try var void volatile while yield" },
                .{ .type_name, "boolean byte char double float int long short" },
                .{ .constant, "true false null" },
            }),
            .at = .attribute,
            .triple = .double,
        },
        .javascript, .jsx => .{ .words = words(.{ .{ .keyword, js_words }, .{ .constant, js_const }, .{ .builtin, js_builtin } }), .template = true, .regex = true, .extra = "$", .at = .attribute, .jsx = true },
        .typescript, .tsx => .{
            .words = words(.{ .{ .keyword, js_words }, .{ .keyword, ts_extra }, .{ .constant, js_const }, .{ .builtin, js_builtin }, .{ .type_name, "string number boolean object bigint symbol" } }),
            .template = true,
            .regex = true,
            .extra = "$",
            .at = .attribute,
            .jsx = lang == .tsx,
        },
        .python => .{
            .words = words(.{
                .{ .keyword, "and as assert async await break case class continue def del elif else except finally for from global if import in is lambda match nonlocal not or pass raise return try while with yield" },
                .{ .constant, "True False None NotImplemented Ellipsis" },
                .{ .variable, "self cls" },
                .{ .type_name, "int float str bytes bool list dict set tuple object complex frozenset bytearray type" },
                .{ .builtin, "abs all any ascii bin breakpoint callable chr dir divmod enumerate eval exec filter format getattr globals hasattr hash help hex id input isinstance issubclass iter len locals map max min next oct open ord pow print property range repr reversed round setattr slice sorted staticmethod classmethod sum super vars zip __import__" },
            }),
            .line = &.{"#"},
            .block = false,
            .triple = .both,
            .at = .attribute,
        },
        .rust => .{
            .words = words(.{
                .{ .keyword, "as async await break const continue crate dyn else enum extern fn for if impl in let loop macro_rules match mod move mut pub ref return static struct super trait type union unsafe use where while yield" },
                .{ .type_name, "bool char f32 f64 i8 i16 i32 i64 i128 isize str u8 u16 u32 u64 u128 usize" },
                .{ .constant, "true false None Some Ok Err" },
                .{ .variable, "self Self" },
            }),
            .nested = true,
            .raw = .rust,
            .lifetimes = true,
            .hash = .attribute,
        },
        .go => .{
            .words = words(.{
                .{ .keyword, "break case chan const continue default defer else fallthrough for func go goto if import interface map package range return select struct switch type var" },
                .{ .type_name, "any bool byte comparable complex64 complex128 error float32 float64 int int8 int16 int32 int64 rune string uint uint8 uint16 uint32 uint64 uintptr" },
                .{ .constant, "true false nil iota" },
                .{ .builtin, "append cap clear close complex copy delete imag len make max min new panic print println real recover" },
            }),
            .raw_tick = true,
        },
        .swift => .{
            .words = words(.{
                .{ .keyword, "actor any as associatedtype async await borrowing break case catch class consuming continue convenience default defer deinit do dynamic else enum extension fallthrough fileprivate final for func get guard if import in indirect infix init inout internal is isolated lazy let macro mutating nonisolated nonmutating open operator optional override postfix precedencegroup prefix private protocol public repeat required rethrows return set some static struct subscript super switch throw throws try typealias unowned var weak where while willSet didSet" },
                .{ .constant, "true false nil" },
                .{ .variable, "self Self" },
                .{ .builtin, "print fatalError precondition assert min max abs zip stride" },
            }),
            .nested = true,
            .single = false,
            .triple = .double,
            .at = .attribute,
            .hash = .directive,
            .raw = .swift,
        },
        .kotlin => .{
            .words = words(.{
                .{ .keyword, "abstract actual annotation as break by catch class companion const constructor continue crossinline data do else enum expect external final finally for fun get if import in infix init inline inner interface internal is lateinit noinline object open operator out override package private protected public reified return sealed set super suspend tailrec throw try typealias val value var vararg when where while" },
                .{ .constant, "true false null" },
                .{ .variable, "this it" },
                .{ .builtin, "println print listOf mapOf setOf mutableListOf mutableMapOf arrayOf require check error" },
            }),
            .nested = true,
            .triple = .double,
            .at = .attribute,
            .interpolate = true,
        },
        .dart => .{
            .words = words(.{
                .{ .keyword, "abstract as assert async await base break case catch class const continue covariant default deferred do else enum export extends extension external factory final finally for get hide if implements import in interface is late library mixin new on operator part required rethrow return sealed set show static super switch sync this throw try typedef var when while with yield" },
                .{ .type_name, "bool double dynamic int num void" },
                .{ .constant, "true false null" },
            }),
            .triple = .both,
            .at = .attribute,
            .interpolate = true,
        },
        .scala => .{
            .words = words(.{
                .{ .keyword, "abstract case catch class def do else enum export extends extension final finally for given if implicit import inline lazy match new object opaque override package private protected return sealed super then this throw trait transparent try type using val var while with yield" },
                .{ .constant, "true false null" },
            }),
            .nested = true,
            .triple = .double,
            .at = .attribute,
            .interpolate = true,
        },
        .php => .{
            .words = words(.{
                .{ .keyword, "abstract and as break callable case catch class clone const continue declare default do echo else elseif empty enddeclare endfor endforeach endif endswitch endwhile enum exit extends final finally fn for foreach function global goto if implements include include_once instanceof insteadof interface isset list match namespace new or print private protected public readonly require require_once return static switch throw trait try unset use var while xor yield" },
                .{ .type_name, "array bool float int iterable mixed never object string void" },
                .{ .constant, "true false null" },
            }),
            .line = &.{ "//", "#" },
            .nocase = true,
            .dollar = true,
            .interpolate = true,
        },
        .ruby => .{
            .words = words(.{
                .{ .keyword, "alias and begin break case class def defined? do else elsif end ensure for if in module next not or redo rescue retry return self super then undef unless until when while yield" },
                .{ .constant, "true false nil" },
                .{ .builtin, "attr_accessor attr_reader attr_writer include extend loop p print private protected public puts raise require require_relative lambda proc" },
            }),
            .line = &.{"#"},
            .block = false,
            .at = .variable,
            .dollar = true,
            .extra = "?!",
        },
        .lua => .{
            .words = words(.{
                .{ .keyword, "and break do else elseif end for function goto if in local not or repeat return then until while" },
                .{ .constant, "true false nil" },
                .{ .variable, "self" },
                .{ .builtin, "assert collectgarbage coroutine debug dofile error getmetatable io ipairs load math next os package pairs pcall print rawequal rawget rawlen rawset require select setmetatable string table tonumber tostring type utf8 xpcall" },
            }),
            .line = &.{"--"},
            .block = false,
            .raw = .lua,
            .caps = false,
        },
        .sql => .{
            .words = words(.{
                .{ .keyword, "add after all alter analyze and any as asc auto_increment autoincrement before begin between both by cascade case cast check collate column commit conflict constraint create cross current database declare default deferrable delete desc distinct do drop each else end escape except exec execute exists explain extension fetch filter first following for foreign from full function grant group grouping having if ignore ilike in index inner insert intersect into is isolation join key last lateral left level like limit lock materialized natural next no not nothing nulls of offset on only or order outer over partition policy preceding primary procedure range recursive references release rename repeatable replace restrict returning returns revoke right rollback row rows savepoint schema select sequence serializable set show table temp temporary then to transaction trigger truncate type unbounded union unique update using vacuum values view when where window with without" },
                .{ .type_name, "bigint bigserial binary bit blob bool boolean bytea char character date datetime decimal double enum float inet int integer interval json jsonb longtext money nchar numeric nvarchar precision real serial smallint text time timestamp timestamptz tinyint uuid varbinary varchar xml" },
                .{ .constant, "true false null current_date current_time current_timestamp" },
                .{ .builtin, "abs avg coalesce concat count date_trunc dense_rank extract first_value greatest lag last_value lead least length lower max min now nullif ntile rank round row_number string_agg array_agg substring sum trim upper" },
            }),
            .line = &.{ "--", "#" },
            .nocase = true,
            .doubled = true,
            .backslash = false,
            .caps = false,
        },
        .powershell => .{
            .words = words(.{
                .{ .keyword, "begin break catch class continue data do dynamicparam else elseif end enum exit filter finally for foreach from function hidden if in param process return static switch throw trap try until using while" },
                .{ .builtin, "echo ls cd cp mv rm cat pwd sort select where measure tee write-host write-output" },
            }),
            .line = &.{"#"},
            .block = false,
            .nocase = true,
            .dollar = true,
            .interpolate = true,
            .backslash = false,
            .doubled = true,
            .extra = "-",
            .caps = false,
        },
        .r => .{
            .words = words(.{
                .{ .keyword, "break else for function if in next repeat return while" },
                .{ .constant, "TRUE FALSE NULL NA NaN Inf NA_integer_ NA_real_ NA_character_ T F" },
                .{ .builtin, "c library require print cat paste paste0 list data.frame matrix length sum mean median sd var min max seq rep apply lapply sapply tapply names nrow ncol str summary head tail plot stop warning" },
            }),
            .line = &.{"#"},
            .block = false,
            .extra = ".",
            .caps = false,
        },
        .perl => .{
            .words = words(.{
                .{ .keyword, "and cmp continue do else elsif eq foreach for ge gt if last le local lt my ne next no not or our package redo require return sub unless until use while xor" },
                .{ .builtin, "bless chomp close defined delete die each eval exists exit grep join keys length map open pop print printf push ref reverse say scalar shift sort splice split sprintf substr unshift values wantarray warn" },
            }),
            .line = &.{"#"},
            .block = false,
            .dollar = true,
            .interpolate = true,
            .at = .variable,
            .caps = false,
        },
        .json => .{ .words = words(.{.{ .constant, "true false null" }}), .caps = false, .calls = false },
        .toml => .{ .words = words(.{.{ .constant, "true false inf nan" }}), .line = &.{"#"}, .block = false, .triple = .both, .caps = false, .calls = false, .extra = "-" },
        else => null,
    };
}

/// Colours one line (without its line ending).
pub fn line(lang: Lang, state: State, text: []const u8, out: []Token) Result {
    var x: Scan = .{ .t = text, .s = state, .out = out };
    switch (lang) {
        .plain => {},
        .yaml => x.yaml(),
        .ini => x.ini(),
        .html, .xml => x.markup(lang == .html),
        .css => x.css(text.len),
        .markdown => x.markdown(),
        .shell => x.shell(0),
        .batch => x.batch(),
        .dockerfile => x.dockerfile(),
        .diff => x.diff(),
        .makefile => x.makefile(),
        .latex => x.latex(),
        .php => x.php(),
        inline else => |l| x.code(comptime l, comptime specOf(l).?, text.len),
    }
    return .{ .count = x.n, .state = x.s, .full = x.full };
}

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

fn hashOf(s: []const u8) u32 {
    var h: u32 = 2166136261;
    for (s) |c| h = (h ^ c) *% 16777619;
    return h;
}

const Scan = struct {
    t: []const u8,
    s: State,
    out: []Token,
    n: usize = 0,
    full: bool = false,
    i: usize = 0,
    /// Recipe lines of a makefile: `$(X)` is a variable.
    make: bool = false,

    fn add(x: *Scan, start: usize, end: usize, kind: Kind) void {
        if (end <= start or kind == .plain) return;
        if (x.n > 0) {
            const last = &x.out[x.n - 1];
            if (last.end == start and last.kind == kind) {
                last.end = @intCast(end);
                return;
            }
        }
        if (x.n == x.out.len) {
            x.full = true;
            return;
        }
        x.out[x.n] = .{ .start = @intCast(start), .end = @intCast(end), .kind = kind };
        x.n += 1;
    }

    fn take(x: *Scan, end: usize, kind: Kind) void {
        x.add(x.i, end, kind);
        x.i = end;
    }

    fn starts(x: *Scan, s: []const u8) bool {
        return std.mem.startsWith(u8, x.t[x.i..], s);
    }

    fn peek(x: *Scan, k: usize) u8 {
        return if (x.i + k < x.t.len) x.t[x.i + k] else 0;
    }

    fn skipSpace(x: *Scan) void {
        while (x.i < x.t.len and (x.t[x.i] == ' ' or x.t[x.i] == '\t')) x.i += 1;
    }

    fn wordEnd(x: *Scan, extra: []const u8) usize {
        var e = x.i;
        while (e < x.t.len and (isWord(x.t[e]) or std.mem.findScalar(u8, extra, x.t[e]) != null)) e += 1;
        return e;
    }

    fn numberEnd(x: *Scan) usize {
        const t = x.t;
        var e = x.i;
        const hex = t[e] == '0' and e + 1 < t.len and (t[e + 1] | 0x20) == 'x';
        while (e < t.len) : (e += 1) {
            const c = t[e];
            if (isWord(c) and c < 0x80) continue;
            if (c == '.' and e + 1 < t.len and std.ascii.isDigit(t[e + 1])) continue;
            if ((c == '+' or c == '-') and !hex and (t[e - 1] | 0x20) == 'e' and e + 1 < t.len and std.ascii.isDigit(t[e + 1])) continue;
            break;
        }
        return e;
    }

    /// A string on one line from its opening quote at `i`.
    fn quoted(x: *Scan, q: u8, end: usize, backslash: bool, doubled: bool, vars: bool) void {
        const t = x.t;
        var from = x.i;
        x.i += 1;
        while (x.i < end) {
            const c = t[x.i];
            if (c == q) {
                x.i += 1;
                if (doubled and x.i < end and t[x.i] == q) {
                    x.i += 1;
                    continue;
                }
                break;
            }
            if (c == '\\' and backslash and x.i + 1 < end) {
                x.add(from, x.i, .string);
                x.add(x.i, x.i + 2, .escape);
                x.i += 2;
                from = x.i;
                continue;
            }
            if (c == '$' and vars and x.i + 1 < end and (isWord(t[x.i + 1]) or t[x.i + 1] == '{')) {
                x.add(from, x.i, .string);
                const at = x.i;
                if (t[at + 1] == '{') {
                    x.i = (std.mem.findScalarPos(u8, t[0..end], at, '}') orelse (end - 1)) + 1;
                } else {
                    x.i += 1;
                    x.i = x.wordEnd("");
                }
                x.add(at, x.i, .variable);
                from = x.i;
                continue;
            }
            x.i += 1;
        }
        x.add(from, x.i, .string);
    }

    /// Goes on in a stretch that ends with `close`, or to the end of the line.
    fn until(x: *Scan, close: []const u8, end: usize, kind: Kind) bool {
        if (std.mem.findPos(u8, x.t[0..end], x.i, close)) |at| {
            x.take(at + close.len, kind);
            x.s.mode = .code;
            return true;
        }
        x.take(end, kind);
        return false;
    }

    fn blockComment(x: *Scan, end: usize, nested: bool) void {
        const t = x.t;
        const from = x.i;
        while (x.i < end) {
            if (t[x.i] == '*' and x.i + 1 < end and t[x.i + 1] == '/') {
                x.i += 2;
                x.s.depth -|= 1;
                if (x.s.depth == 0) {
                    x.s.mode = .code;
                    break;
                }
            } else if (nested and t[x.i] == '/' and x.i + 1 < end and t[x.i + 1] == '*') {
                x.i += 2;
                x.s.depth +|= 1;
            } else x.i += 1;
        }
        x.add(from, x.i, .comment);
    }

    /// Text of a template literal up to its end or a `${`.
    fn template(x: *Scan, end: usize) void {
        const t = x.t;
        var from = x.i;
        while (x.i < end) switch (t[x.i]) {
            '\\' => {
                x.add(from, x.i, .string);
                x.add(x.i, @min(x.i + 2, end), .escape);
                x.i = @min(x.i + 2, end);
                from = x.i;
            },
            '`' => {
                x.i += 1;
                x.add(from, x.i, .string);
                x.s.mode = .code;
                return;
            },
            '$' => {
                if (x.i + 1 < end and t[x.i + 1] == '{' and x.s.level < 8) {
                    x.add(from, x.i, .string);
                    x.add(x.i, x.i + 2, .punctuation);
                    x.i += 2;
                    x.enter(false);
                    return;
                }
                x.i += 1;
            },
            else => x.i += 1,
        };
        x.add(from, x.i, .string);
    }

    fn enter(x: *Scan, from_tag: bool) void {
        const shift: u3 = @intCast(x.s.level);
        if (from_tag) x.s.tags |= @as(u8, 1) << shift else x.s.tags &= ~(@as(u8, 1) << shift);
        x.s.level += 1;
        x.s.braces <<= 4;
        x.s.mode = .code;
    }

    fn brace(x: *Scan, open: bool) void {
        const top = x.s.braces & 15;
        if (open) {
            if (top < 15) x.s.braces += 1;
        } else if (top > 0) x.s.braces -= 1 else {
            x.s.level -= 1;
            x.s.braces >>= 4;
            x.s.mode = if ((x.s.tags >> @intCast(x.s.level)) & 1 != 0) .tag else .template;
        }
    }

    fn rawString(x: *Scan, comptime how: Raw, end: usize) bool {
        const t = x.t[0..end];
        var k = x.i;
        switch (how) {
            .none => return false,
            .rust => {
                if (t[k] == 'b') k += 1;
                if (k >= end or t[k] != 'r') return false;
                k += 1;
                const h = k;
                while (k < end and t[k] == '#') k += 1;
                if (k >= end or t[k] != '"') return false;
                x.s.ch = '"';
                x.s.depth = @intCast(@min(k - h, 255));
                x.s.mode = .raw;
                x.take(k + 1, .string);
            },
            .swift => {
                const h = k;
                while (k < end and t[k] == '#' and k - h < 20) k += 1;
                if (k == h or k - h > 16 or k >= end or t[k] != '"') return false;
                x.s.ch = '"';
                x.s.depth = @intCast(@min(k - h, 255));
                x.s.mode = .raw;
                x.take(k + 1, .string);
            },
            .cpp => {
                if (!std.mem.startsWith(u8, t[k..], "R\"")) return false;
                const p = std.mem.findScalarPos(u8, t[0..@min(end, k + 20)], k + 2, '(') orelse return false;
                if (p - (k + 2) > 16) return false;
                x.s.ch = ')';
                x.s.depth = @intCast(p - (k + 2));
                x.s.hash = hashOf(t[k + 2 .. p]);
                x.s.mode = .raw;
                x.take(p + 1, .string);
            },
            .lua => {
                if (t[k] != '[') return false;
                k += 1;
                const h = k;
                while (k < end and t[k] == '=') k += 1;
                if (k >= end or t[k] != '[') return false;
                x.s.ch = ']';
                x.s.depth = @intCast(@min(k - h, 255));
                x.s.mode = .raw;
                x.take(k + 1, .string);
            },
            .csharp => {
                while (k < end and k < x.i + 4 and (t[k] == '$' or t[k] == '@')) k += 1;
                if (k == x.i or k >= end or t[k] != '"' or std.mem.findScalar(u8, t[x.i..k], '@') == null) return false;
                x.s.ch = '@';
                x.s.mode = .raw;
                x.take(k + 1, .string);
            },
            .python => return false,
        }
        x.rawRest(end, .string);
        return true;
    }

    fn rawRest(x: *Scan, end: usize, kind: Kind) void {
        const t = x.t[0..end];
        const from = x.i;
        while (x.i < end) : (x.i += 1) {
            const c = t[x.i];
            var stop: ?usize = null;
            switch (x.s.ch) {
                '"' => if (c == '"') {
                    var k = x.i + 1;
                    while (k < end and t[k] == '#' and k - x.i - 1 < x.s.depth) k += 1;
                    if (k - x.i - 1 == x.s.depth) stop = k;
                },
                ')' => if (c == ')' and x.i + 1 + x.s.depth < end and t[x.i + 1 + x.s.depth] == '"' and hashOf(t[x.i + 1 ..][0..x.s.depth]) == x.s.hash) {
                    stop = x.i + 2 + x.s.depth;
                },
                ']' => if (c == ']') {
                    var k = x.i + 1;
                    while (k < end and t[k] == '=') k += 1;
                    if (k < end and t[k] == ']' and k - x.i - 1 == x.s.depth) stop = k + 1;
                },
                '`' => if (c == '`') {
                    stop = x.i + 1;
                },
                else => if (c == '"') {
                    if (x.i + 1 < end and t[x.i + 1] == '"') x.i += 1 else stop = x.i + 1;
                },
            }
            if (stop) |e| {
                x.i = e;
                x.s.mode = .code;
                x.s.depth = 0;
                x.s.hash = 0;
                break;
            }
        }
        x.add(from, x.i, kind);
    }

    /// The common scanner, up to `end`.
    fn code(x: *Scan, comptime lang: Lang, comptime spec: Spec, end: usize) void {
        const t = x.t[0..end];
        // The last thing seen could end a value: `/` divides, `<` compares.
        var value = false;
        var member = false;
        const first = x.i;
        while (x.i < end) {
            switch (x.s.mode) {
                .block_comment => {
                    x.blockComment(end, spec.nested);
                    continue;
                },
                .triple => {
                    const close: []const u8 = if (x.s.ch == '\'') "'''" else "\"\"\"";
                    _ = x.until(close, end, .string);
                    value = true;
                    continue;
                },
                .raw => {
                    x.rawRest(end, if (x.s.hash == 1 and x.s.ch == ']') .comment else .string);
                    value = true;
                    continue;
                },
                .template => {
                    x.template(end);
                    value = true;
                    continue;
                },
                .tag => {
                    x.attributes(end, true);
                    value = false;
                    continue;
                },
                .markup_comment => {
                    if (lang == .powershell) _ = x.until("#>", end, .comment) else _ = x.until("=end", end, .comment);
                    continue;
                },
                else => x.s.mode = .code,
            }
            const c = t[x.i];
            if (c == ' ' or c == '\t' or c == '\r') {
                x.i += 1;
                continue;
            }
            const was_member = member;
            member = false;
            // Comments.
            if (lang == .lua and x.starts("--[")) {
                const at = x.i;
                x.i += 2;
                if (x.rawString(.lua, end)) {
                    // Repaint: it is a comment.
                    x.repaint(at, .comment);
                    if (x.s.mode == .raw) x.s.hash = 1;
                    continue;
                }
                x.i = at;
            }
            if (lang == .powershell and x.starts("<#")) {
                x.s.mode = .markup_comment;
                continue;
            }
            if (lang == .ruby and x.i == 0 and x.starts("=begin")) {
                x.s.mode = .markup_comment;
                continue;
            }
            const comment = inline for (spec.line) |p| {
                if (x.starts(p)) break true;
            } else false;
            if (comment and !(lang == .php and x.starts("#["))) {
                var stop = end;
                if (lang == .php) stop = std.mem.findPos(u8, t, x.i, "?>") orelse end;
                x.take(stop, .comment);
                continue;
            }
            if (spec.block and c == '/' and x.peek(1) == '*' and x.i + 1 < end) {
                x.s.mode = .block_comment;
                x.s.depth = 1;
                const from = x.i;
                x.i += 2;
                x.add(from, x.i, .comment);
                continue;
            }
            // Strings.
            if (lang == .zig and x.starts("\\\\")) {
                x.take(end, .string);
                continue;
            }
            if (spec.triple != .none and ((c == '"' and x.starts("\"\"\"")) or (spec.triple == .both and c == '\'' and x.starts("'''")))) {
                x.s.mode = .triple;
                x.s.ch = c;
                x.add(x.i, x.i + 3, .string);
                x.i = @min(x.i + 3, end);
                continue;
            }
            if (spec.raw != .none and (c == 'r' or c == 'b' or c == 'R' or c == '[' or c == '$' or c == '@' or c == '#') and
                (spec.raw != .lua or !value or x.peek(1) == '=') and x.rawString(spec.raw, end))
            {
                value = true;
                continue;
            }
            if (c == '"' and spec.double) {
                const from = x.i;
                x.quoted('"', end, spec.backslash, spec.doubled, spec.interpolate);
                if (lang == .json or lang == .toml) x.key(from, end);
                if (lang == .sql) x.repaint(from, .property);
                value = true;
                continue;
            }
            if (c == '\'' and spec.lifetimes and x.i + 2 < end and isWord(t[x.i + 1]) and t[x.i + 2] != '\'') {
                x.i += 1;
                const e = @min(x.wordEnd(""), end);
                x.add(x.i - 1, e, .variable);
                x.i = e;
                continue;
            }
            if (c == '\'' and spec.single) {
                x.quoted('\'', end, spec.backslash, spec.doubled, false);
                value = true;
                continue;
            }
            if (c == '`' and spec.template) {
                x.s.mode = .template;
                x.take(x.i + 1, .string);
                continue;
            }
            if (c == '`' and spec.raw_tick) {
                x.s.mode = .raw;
                x.s.ch = '`';
                x.take(x.i + 1, .string);
                continue;
            }
            // Numbers.
            if (std.ascii.isDigit(c)) {
                x.take(@min(x.numberEnd(), end), .number);
                value = true;
                continue;
            }
            // Signs that start a word.
            if (c == '@' and spec.at != .none and x.i + 1 < end and (isWord(x.peek(1)) or x.peek(1) == '@' or (spec.at == .builtin and x.peek(1) == '"'))) {
                const from = x.i;
                x.i += 1;
                if (x.t[x.i] == '@') x.i += 1;
                const e = @min(x.wordEnd("."[0..@intFromBool(spec.at == .attribute)]), end);
                x.add(from, e, switch (spec.at) {
                    .builtin => .builtin,
                    .variable => .variable,
                    else => .preprocessor,
                });
                x.i = @max(e, x.i);
                value = true;
                continue;
            }
            if (c == '$' and spec.dollar and x.i + 1 < end and (isWord(x.peek(1)) or x.peek(1) == '{')) {
                const from = x.i;
                x.i += 1;
                x.i = if (t[x.i] == '{') (std.mem.findScalarPos(u8, t, x.i, '}') orelse (end - 1)) + 1 else @min(x.wordEnd(":"[0..@intFromBool(lang == .powershell)]), end);
                x.add(from, x.i, .variable);
                value = true;
                continue;
            }
            if (c == '#') switch (spec.hash) {
                .directive => if (lang == .swift or std.mem.trim(u8, t[first..x.i], " \t").len == 0) {
                    x.directive(lang, end);
                    continue;
                },
                .attribute => if (x.peek(1) == '[' or (x.peek(1) == '!' and x.peek(2) == '[')) {
                    x.take(@min((std.mem.findScalarPos(u8, t, x.i, ']') orelse (end - 1)) + 1, end), .preprocessor);
                    continue;
                },
                else => {},
            };
            // Words.
            if (isWord(c) or (spec.extra.len > 0 and spec.extra[0] == '$' and c == '$') or (lang == .powershell and c == '-' and std.ascii.isAlphabetic(x.peek(1)))) {
                const from = x.i;
                x.i = @min(x.wordEnd(spec.extra), end);
                x.word(spec, lang, from, end, was_member, &value);
                continue;
            }
            if (spec.jsx and c == '<' and ((!value and (isWord(x.peek(1)) or x.peek(1) == '>')) or (x.peek(1) == '/' and (isWord(x.peek(2)) or x.peek(2) == '>')))) {
                x.openTag();
                continue;
            }
            if (spec.regex and c == '/' and !value) {
                if (x.regexEnd(end)) |e| {
                    x.take(e, .string);
                    value = true;
                    continue;
                }
            }
            if ((c == '{' or c == '}') and x.s.level > 0) {
                x.add(x.i, x.i + 1, .punctuation);
                x.i += 1;
                x.brace(c == '{');
                value = c == '}';
                continue;
            }
            if (c == '.' and x.peek(1) != '.') member = true;
            const open = std.mem.findScalar(u8, "()[]{},;:.", c) != null;
            x.take(x.i + 1, if (open) .punctuation else .operator);
            value = c == ')' or c == ']' or c == '}';
        }
        // An empty line inside a mode keeps the mode.
    }

    fn repaint(x: *Scan, from: usize, kind: Kind) void {
        while (x.n > 0 and x.out[x.n - 1].start >= from) x.n -= 1;
        // The token before may have been joined with this one.
        if (x.n > 0 and x.out[x.n - 1].end > from) x.out[x.n - 1].end = @intCast(from);
        x.add(from, x.i, kind);
    }

    /// A string before `:` is a key.
    fn key(x: *Scan, from: usize, end: usize) void {
        var k = x.i;
        while (k < end and (x.t[k] == ' ' or x.t[k] == '\t')) k += 1;
        if (k < end and (x.t[k] == ':' or x.t[k] == '=')) x.repaint(from, .property);
    }

    fn word(x: *Scan, comptime spec: Spec, comptime lang: Lang, from: usize, end: usize, member: bool, value: *bool) void {
        const t = x.t[0..end];
        const w = t[from..x.i];
        var low: [24]u8 = undefined;
        const found: ?Kind = if (w.len > low.len) null else spec.words.get(if (spec.nocase) loweredInto(&low, w) else w);
        value.* = true;
        if (found) |k| if (!member or k == .constant) {
            // `type:` and `default:` in an object are keys, in a switch not;
            // both read well as they are.
            x.add(from, x.i, k);
            if (k == .keyword) value.* = false;
            return;
        };
        if (lang == .zig and w.len > 1 and (w[0] == 'u' or w[0] == 'i')) {
            const digits = for (w[1..]) |c| {
                if (!std.ascii.isDigit(c)) break false;
            } else true;
            if (digits) return x.add(from, x.i, .type_name);
        }
        var k = x.i;
        while (k < end and t[k] == ' ') k += 1;
        const next = if (k < end) t[k] else 0;
        if (lang == .toml) return x.add(from, x.i, if (next == '=' or next == '.' or next == ']') .property else .plain);
        if (lang == .json) return x.add(from, x.i, if (next == ':') .property else .plain);
        // String prefixes: f"", b"", L"".
        if (w.len <= 2 and (next == '"' or next == '\'') and k == x.i and spec.double and lang != .sql) return x.add(from, x.i, .string);
        if (lang == .rust and next == '!' and k == x.i) {
            x.i += 1;
            return x.add(from, x.i, .builtin);
        }
        if (lang == .powershell and std.mem.findScalar(u8, w, '-') != null) return x.add(from, x.i, if (w[0] == '-') .operator else .function);
        if (spec.calls and next == '(') return x.add(from, x.i, .function);
        if (spec.caps and std.ascii.isUpper(w[0])) {
            // ALL_CAPS is a constant.
            const loud = w.len > 1 and for (w) |c| {
                if (std.ascii.isLower(c)) break false;
            } else true;
            return x.add(from, x.i, if (loud) .constant else .type_name);
        }
        if (member) x.add(from, x.i, .property);
    }

    fn directive(x: *Scan, comptime lang: Lang, end: usize) void {
        const t = x.t[0..end];
        const from = x.i;
        x.i += 1;
        x.skipSpace();
        x.i = @min(x.wordEnd(""), end);
        const name = std.mem.trim(u8, t[from + 1 .. @max(x.i, from + 1)], " \t");
        x.add(from, x.i, .preprocessor);
        if (lang == .c or lang == .cpp) {
            if (std.mem.eql(u8, name, "include") or std.mem.eql(u8, name, "import")) {
                x.skipSpace();
                if (x.i < end and t[x.i] == '<') x.take(@min((std.mem.findScalarPos(u8, t, x.i, '>') orelse (end - 1)) + 1, end), .string);
            } else if (std.mem.eql(u8, name, "error") or std.mem.eql(u8, name, "pragma")) x.take(end, .preprocessor);
        }
    }

    fn regexEnd(x: *Scan, end: usize) ?usize {
        const t = x.t;
        const stop = @min(end, x.i + 600);
        var k = x.i + 1;
        if (k >= end or t[k] == '/' or t[k] == ' ' or t[k] == '=') return null;
        var set = false;
        while (k < stop) : (k += 1) switch (t[k]) {
            '\\' => k += 1,
            '[' => set = true,
            ']' => set = false,
            '/' => if (!set) {
                k += 1;
                while (k < end and std.ascii.isAlphabetic(t[k])) k += 1;
                return k;
            },
            else => {},
        };
        return null;
    }

    // ── Markup ───────────────────────────────────────────────────────────

    fn openTag(x: *Scan) void {
        const from = x.i;
        x.i += 1;
        if (x.peek(0) == '/' or x.peek(0) == '?' or x.peek(0) == '!') x.i += 1;
        x.add(from, x.i, .punctuation);
        x.take(x.wordEnd("-:."), .tag);
        x.s.mode = .tag;
    }

    fn attributes(x: *Scan, end: usize, jsx: bool) void {
        const t = x.t;
        if (x.s.ch != 0) {
            // A quoted value over several lines.
            const q = x.s.ch;
            const at = std.mem.findScalarPos(u8, t[0..end], x.i, q);
            x.take(if (at) |a| a + 1 else end, .string);
            if (at != null) x.s.ch = 0;
        }
        while (x.i < end) {
            const c = t[x.i];
            switch (c) {
                '>' => {
                    x.take(x.i + 1, .punctuation);
                    x.s.mode = .code;
                    return;
                },
                '"', '\'' => {
                    const at = std.mem.findScalarPos(u8, t[0..end], x.i + 1, c);
                    x.take(if (at) |a| a + 1 else end, .string);
                    if (at == null) x.s.ch = c;
                },
                '{' => {
                    x.take(x.i + 1, .punctuation);
                    if (jsx and x.s.level < 8) return x.enter(true);
                },
                '=', '/', '?' => x.take(x.i + 1, .punctuation),
                else => if (isWord(c) or c == ':' or c == '@' or c == '#') {
                    x.i += 1;
                    const e = @min(x.wordEnd("-:.@"), end);
                    x.i -= 1;
                    x.take(e, .property);
                } else {
                    x.i += 1;
                },
            }
        }
    }

    fn entity(x: *Scan) void {
        var e = x.i + 1;
        while (e < x.t.len and e - x.i < 12 and (std.ascii.isAlphanumeric(x.t[e]) or x.t[e] == '#')) e += 1;
        if (e < x.t.len and x.t[e] == ';' and e > x.i + 1) x.take(e + 1, .escape) else x.i += 1;
    }

    fn markup(x: *Scan, html: bool) void {
        const t = x.t;
        while (true) {
            if (x.s.host == .script or x.s.host == .style) {
                const script = x.s.host == .script;
                const close: []const u8 = if (script) "</script" else "</style";
                const stop = std.ascii.findIgnoreCasePos(t, x.i, close) orelse t.len;
                if (script) x.code(.javascript, comptime blk: {
                    var s = specOf(.javascript).?;
                    s.jsx = false;
                    break :blk s;
                }, stop) else x.css(stop);
                if (stop == t.len) return;
                x.s = .{};
                x.i = stop;
            }
            if (x.i >= t.len) return;
            switch (x.s.mode) {
                .markup_comment => {
                    _ = x.until(if (x.s.ch == ']') "]]>" else "-->", t.len, if (x.s.ch == ']') .string else .comment);
                    if (x.s.mode == .code) x.s.ch = 0;
                    continue;
                },
                .tag => {
                    const host: Host = switch (x.s.depth) {
                        1 => .script,
                        2 => .style,
                        else => .none,
                    };
                    const before = x.i;
                    x.attributes(t.len, false);
                    if (x.s.mode == .code) {
                        x.s.depth = 0;
                        if (!(x.i >= 2 and x.i - 2 >= before and t[x.i - 2] == '/')) x.s.host = host;
                    }
                    continue;
                },
                else => {},
            }
            if (t[x.i] == '&') {
                x.entity();
                continue;
            }
            if (t[x.i] != '<') {
                x.i += 1;
                continue;
            }
            if (x.starts("<!--")) {
                x.s.mode = .markup_comment;
                continue;
            }
            if (x.starts("<![CDATA[")) {
                x.s.mode = .markup_comment;
                x.s.ch = ']';
                continue;
            }
            const n = x.peek(1);
            if (!isWord(n) and n != '/' and n != '!' and n != '?') {
                x.i += 1;
                continue;
            }
            const rest = t[x.i..];
            x.openTag();
            x.s.depth = 0;
            if (html) {
                if (std.ascii.startsWithIgnoreCase(rest, "<script")) x.s.depth = 1;
                if (std.ascii.startsWithIgnoreCase(rest, "<style")) x.s.depth = 2;
            }
        }
    }

    fn php(x: *Scan) void {
        const spec = comptime specOf(.php).?;
        while (x.i < x.t.len) {
            if (x.s.host == .php_text) {
                if (std.mem.findPos(u8, x.t, x.i, "<?")) |at| {
                    x.i = at;
                } else return;
            }
            if (x.starts("<?")) {
                x.s = .{};
                x.i += 2;
                const e = x.wordEnd("=");
                x.add(x.i - 2, e, .preprocessor);
                x.i = e;
            }
            const stop = std.mem.findPos(u8, x.t, x.i, "?>") orelse x.t.len;
            const inside = x.s.mode == .block_comment;
            x.code(.php, spec, if (inside) x.t.len else stop);
            if (x.i < x.t.len and x.starts("?>")) {
                x.take(x.i + 2, .preprocessor);
                x.s = .{ .host = .php_text };
            }
        }
    }

    fn css(x: *Scan, end: usize) void {
        const t = x.t[0..end];
        while (x.i < end) {
            if (x.s.mode == .block_comment) {
                x.blockComment(end, false);
                // `depth` counts comments only; braces are in `braces`.
                continue;
            }
            const c = t[x.i];
            switch (c) {
                '/' => if (x.i + 1 < end and t[x.i + 1] == '*') {
                    x.s.mode = .block_comment;
                    x.s.depth = 1;
                    x.take(x.i + 2, .comment);
                } else if (x.i + 1 < end and t[x.i + 1] == '/' and (x.i == 0 or t[x.i - 1] != ':')) {
                    x.take(end, .comment);
                } else x.take(x.i + 1, .operator),
                '"', '\'' => x.quoted(c, end, true, false, false),
                '{' => {
                    x.s.braces +|= 1;
                    x.take(x.i + 1, .punctuation);
                },
                '}' => {
                    x.s.braces -|= 1;
                    x.take(x.i + 1, .punctuation);
                },
                '@' => {
                    x.i += 1;
                    const e = @min(x.wordEnd("-"), end);
                    x.i -= 1;
                    x.take(@max(e, x.i + 1), .keyword);
                },
                '#', '.' => {
                    x.i += 1;
                    const e = @min(x.wordEnd("-"), end);
                    x.i -= 1;
                    const number = x.s.braces > 0 and (c == '#' or (e > x.i + 1 and std.ascii.isDigit(t[x.i + 1])));
                    x.take(@max(e, x.i + 1), if (e == x.i + 1) .punctuation else if (number) .number else .type_name);
                },
                '$' => {
                    x.i += 1;
                    const e = @min(x.wordEnd("-"), end);
                    x.i -= 1;
                    x.take(@max(e, x.i + 1), .variable);
                },
                '0'...'9' => {
                    var e = @min(x.numberEnd(), end);
                    if (e < end and t[e] == '%') e += 1;
                    x.take(e, .number);
                },
                else => if (isWord(c) or (c == '-' and x.i + 1 < end and (isWord(t[x.i + 1]) or t[x.i + 1] == '-'))) {
                    const from = x.i;
                    x.i = @min(x.wordEnd("-"), end);
                    var k = x.i;
                    while (k < end and t[k] == ' ') k += 1;
                    const next = if (k < end) t[k] else 0;
                    const kind: Kind = if (std.mem.startsWith(u8, t[from..], "--"))
                        .variable
                    else if (next == '(' and k == x.i)
                        .function
                    else if (next == ':' and (x.s.braces > 0 or (from > 0 and t[from - 1] == '(')))
                        .property
                    else if (x.s.braces == 0)
                        .tag
                    else
                        .plain;
                    x.add(from, x.i, kind);
                } else if (std.mem.findScalar(u8, "()[]:;,", c) != null) {
                    x.take(x.i + 1, .punctuation);
                } else if (c == ' ' or c == '\t') {
                    x.i += 1;
                } else x.take(x.i + 1, .operator),
            }
        }
    }

    // ── Configuration formats ────────────────────────────────────────────

    fn yaml(x: *Scan) void {
        const t = x.t;
        x.skipSpace();
        const indent = x.i;
        if (x.s.mode == .raw) {
            // A block scalar goes on while lines are indented deeper.
            if (x.i >= t.len) return;
            if (indent > x.s.hash) return x.take(t.len, .string);
            x.s = .{};
        }
        if (x.starts("---") or x.starts("...")) return x.take(t.len, .preprocessor);
        while (x.starts("- ")) {
            x.take(x.i + 1, .punctuation);
            x.skipSpace();
        }
        var column = x.i;
        if (indent < x.i) column = indent;
        // `key:` first.
        if (x.i < t.len and t[x.i] != '#' and t[x.i] != '"' and t[x.i] != '\'' and t[x.i] != '{' and t[x.i] != '[') {
            var k = x.i;
            while (k < t.len) : (k += 1) {
                if (t[k] == ':' and (k + 1 == t.len or t[k + 1] == ' ')) {
                    x.take(k, .property);
                    break;
                }
                if (t[k] == '#' and k > 0 and t[k - 1] == ' ') break;
            }
        }
        var plain = false;
        while (x.i < t.len) {
            const c = t[x.i];
            switch (c) {
                ' ', '\t' => x.i += 1,
                '#' => if (x.i == 0 or t[x.i - 1] == ' ' or t[x.i - 1] == '\t') return x.take(t.len, .comment) else {
                    x.i += 1;
                },
                '"', '\'' => {
                    const from = x.i;
                    x.quoted(c, t.len, c == '"', c == '\'', false);
                    x.key(from, t.len);
                },
                '|', '>' => {
                    const rest = std.mem.trim(u8, t[x.i + 1 ..], " \t0123456789+-");
                    if (!plain and (rest.len == 0 or rest[0] == '#')) {
                        x.take(x.i + 1, .operator);
                        x.s.mode = .raw;
                        x.s.hash = @intCast(@min(column, 1 << 20));
                    } else x.i += 1;
                },
                '&', '*' => {
                    x.i += 1;
                    const e = x.wordEnd("-");
                    x.i -= 1;
                    x.take(@max(e, x.i + 1), .variable);
                },
                '!' => {
                    x.i += 1;
                    const e = x.wordEnd("-!/");
                    x.i -= 1;
                    x.take(@max(e, x.i + 1), .type_name);
                },
                ':', ',', '[', ']', '{', '}', '-' => x.take(x.i + 1, .punctuation),
                else => if (isWord(c)) {
                    const from = x.i;
                    x.i = x.wordEnd("-./+");
                    const w = t[from..x.i];
                    plain = true;
                    if (constantWord(w)) x.add(from, x.i, .constant) else if (std.ascii.isDigit(w[0]) and isNumber(w)) x.add(from, x.i, .number) else if (x.i < t.len and t[x.i] == ':') x.add(from, x.i, .property) else x.add(from, x.i, .string);
                } else {
                    x.i += 1;
                },
            }
        }
    }

    fn ini(x: *Scan) void {
        const t = x.t;
        x.skipSpace();
        if (x.i >= t.len) return;
        switch (t[x.i]) {
            '#', ';', '!' => return x.take(t.len, .comment),
            '[' => return x.take((std.mem.findScalarPos(u8, t, x.i, ']') orelse (t.len - 1)) + 1, .heading),
            else => {},
        }
        if (x.starts("export ")) x.take(x.i + 6, .keyword);
        const eq = std.mem.findAnyPos(u8, t, x.i, "=:") orelse return;
        x.take(eq, .property);
        x.take(eq + 1, .operator);
        while (x.i < t.len) {
            const c = t[x.i];
            if (c == '"' or c == '\'') x.quoted(c, t.len, true, false, true) else if (isWord(c)) {
                const from = x.i;
                x.i = x.wordEnd("-./:");
                const w = t[from..x.i];
                x.add(from, x.i, if (constantWord(w)) .constant else if (isNumber(w)) .number else .string);
            } else if ((c == '#' or c == ';') and t[x.i - 1] == ' ') {
                x.take(t.len, .comment);
            } else x.i += 1;
        }
    }

    // ── Shells and build files ───────────────────────────────────────────

    const shell_words = words(.{
        .{ .keyword, "if then else elif fi for while until do done case esac in function select time return break continue exit local export readonly declare typeset unset shift trap eval exec set source" },
        .{ .builtin, "echo printf read cd pwd test alias command type wait kill sudo apt apt-get yum dnf brew pacman pip pip3 npm npx yarn pnpm bun cargo go zig sig git docker kubectl curl wget ssh scp rsync tar unzip zip make cmake python python3 node grep sed awk find xargs sort uniq head tail cat ls cp mv rm mkdir rmdir touch chmod chown ln tee cut tr wc diff systemctl journalctl conda uv" },
        .{ .constant, "true false" },
    });

    fn shell(x: *Scan, from_col: usize) void {
        const t = x.t;
        x.i = @max(x.i, from_col);
        if (x.s.mode == .heredoc) {
            const w = std.mem.trim(u8, t, " \t");
            if (w.len == x.s.depth and hashOf(w) == x.s.hash) {
                x.s = .{};
                return x.take(t.len, .keyword);
            }
            return x.take(t.len, .string);
        }
        if (x.s.mode == .raw) {
            // A quoted string over several lines.
            const q = x.s.ch;
            var k = x.i;
            while (k < t.len and t[k] != q) k += if (t[k] == '\\' and q == '"') 2 else 1;
            if (k >= t.len) return x.take(t.len, .string);
            x.take(k + 1, .string);
            x.s = .{};
        }
        if (x.starts("$ ") or x.starts("% ")) x.take(x.i + 1, .punctuation);
        // `depth` tells a continued line whether a command comes next.
        var command = x.s.mode != .continued or x.s.depth == 1;
        x.s.mode = .code;
        x.s.depth = 0;
        while (x.i < t.len) {
            const c = t[x.i];
            switch (c) {
                ' ', '\t' => x.i += 1,
                '#' => if (x.i == 0 or t[x.i - 1] == ' ' or t[x.i - 1] == '\t' or t[x.i - 1] == ';') return x.take(t.len, .comment) else {
                    x.i += 1;
                },
                '"', '\'' => {
                    // Does it end on this line?
                    var k = x.i + 1;
                    while (k < t.len and t[k] != c) k += if (t[k] == '\\' and c == '"') 2 else 1;
                    const open = k >= t.len;
                    x.quoted(c, t.len, c == '"', false, c == '"');
                    if (open) {
                        x.s.mode = .raw;
                        x.s.ch = c;
                    }
                    command = false;
                },
                '$' => {
                    const from = x.i;
                    const n = x.peek(1);
                    if (n == '{') {
                        x.i = (std.mem.findScalarPos(u8, t, x.i, '}') orelse (t.len - 1)) + 1;
                    } else if (n == '(' and x.make) {
                        x.i = (std.mem.findScalarPos(u8, t, x.i, ')') orelse (t.len - 1)) + 1;
                    } else if (n == '(') {
                        x.i += 2;
                        x.add(from, x.i, .punctuation);
                        command = true;
                        continue;
                    } else {
                        x.i += 1;
                        const e = x.wordEnd("");
                        x.i = if (e == x.i and x.i < t.len) x.i + 1 else e;
                    }
                    x.add(from, x.i, .variable);
                    command = false;
                },
                '<' => {
                    if (x.starts("<<") and !x.starts("<<<")) {
                        var k = x.i + 2;
                        if (k < t.len and t[k] == '-') k += 1;
                        while (k < t.len and (t[k] == ' ' or t[k] == '"' or t[k] == '\'')) k += 1;
                        x.take(k, .operator);
                        const e = x.wordEnd("");
                        if (e > x.i and e - x.i < 256) {
                            x.s.mode = .heredoc;
                            x.s.hash = hashOf(t[x.i..e]);
                            x.s.depth = @intCast(e - x.i);
                            x.take(e, .keyword);
                        }
                    } else x.take(x.i + 1, .operator);
                },
                '|', '&', ';', '(', '`' => {
                    x.take(x.i + 1, .operator);
                    command = true;
                },
                '\\' => {
                    if (x.i + 1 >= t.len) {
                        x.take(t.len, .escape);
                        if (x.s.mode == .code) {
                            x.s.mode = .continued;
                            x.s.depth = @intFromBool(command);
                        }
                    } else x.take(x.i + 2, .escape);
                },
                '-' => {
                    const e = x.wordEnd("-");
                    x.take(@max(e, x.i + 1), if (x.i == 0 or t[x.i - 1] == ' ') .property else .plain);
                },
                else => if (isWord(c) or c == '.' or c == '/' or c == '~') {
                    const from = x.i;
                    x.i = x.wordEnd("-./~:@%+,");
                    const w = t[from..x.i];
                    if (x.i < t.len and t[x.i] == '=') {
                        x.add(from, x.i, .variable);
                        x.take(x.i + 1, .operator);
                        continue;
                    }
                    const known = if (w.len <= 24) shell_words.get(w) else null;
                    if (known == .keyword) {
                        x.add(from, x.i, .keyword);
                        command = true;
                    } else if (command) {
                        x.add(from, x.i, if (known != null) .builtin else .function);
                        // The program after sudo is a command as well.
                        command = std.mem.eql(u8, w, "sudo");
                    } else if (known == .constant) {
                        x.add(from, x.i, .constant);
                    } else if (isNumber(w)) x.add(from, x.i, .number);
                } else x.take(x.i + 1, .operator),
            }
        }
    }

    const batch_words = words(.{
        .{ .keyword, "if else for do in not exist defined errorlevel goto call exit setlocal endlocal shift set equ neq lss leq gtr geq enabledelayedexpansion" },
        .{ .builtin, "echo cd chdir copy del dir md mkdir move pause popd pushd ren rd rmdir start title type xcopy robocopy timeout where findstr find powershell cls color tasklist taskkill reg net sc" },
        .{ .constant, "on off nul" },
    });

    fn batch(x: *Scan) void {
        const t = x.t;
        x.skipSpace();
        if (x.starts("::") or std.ascii.startsWithIgnoreCase(t[x.i..], "rem ") or std.ascii.eqlIgnoreCase(t[x.i..], "rem")) return x.take(t.len, .comment);
        if (x.i < t.len and t[x.i] == ':') return x.take(t.len, .heading);
        while (x.i < t.len) {
            const c = t[x.i];
            if (c == '"') {
                x.quoted('"', t.len, false, false, false);
            } else if (c == '%' or c == '!') {
                const from = x.i;
                if (std.mem.findScalarPos(u8, t, x.i + 1, c)) |e| x.i = e + 1 else {
                    x.i = @min(x.i + 3, t.len);
                }
                if (c == '%' and from + 1 < t.len and (std.ascii.isDigit(t[from + 1]) or t[from + 1] == '~' or t[from + 1] == '%')) x.i = @min(from + 3, t.len);
                x.add(from, x.i, .variable);
            } else if (isWord(c)) {
                const from = x.i;
                x.i = x.wordEnd("");
                var low: [24]u8 = undefined;
                const w = t[from..x.i];
                if (w.len <= 24) if (batch_words.get(loweredInto(&low, w))) |k| {
                    x.add(from, x.i, k);
                    continue;
                };
                if (isNumber(w)) x.add(from, x.i, .number);
            } else if (c == '/' and x.i + 1 < t.len and isWord(t[x.i + 1])) {
                x.i += 1;
                const e = x.wordEnd("");
                x.i -= 1;
                x.take(e, .property);
            } else if (std.mem.findScalar(u8, "|&<>=()@^", c) != null) {
                x.take(x.i + 1, .operator);
            } else x.i += 1;
        }
    }

    fn dockerfile(x: *Scan) void {
        const t = x.t;
        if (x.s.mode == .continued or x.s.mode == .heredoc or x.s.mode == .raw) return x.shell(0);
        x.skipSpace();
        if (x.i < t.len and t[x.i] == '#') return x.take(t.len, .comment);
        const from = x.i;
        x.i = x.wordEnd("");
        const list = [_][]const u8{ "FROM", "RUN", "CMD", "LABEL", "EXPOSE", "ENV", "ADD", "COPY", "ENTRYPOINT", "VOLUME", "USER", "WORKDIR", "ARG", "ONBUILD", "STOPSIGNAL", "HEALTHCHECK", "SHELL", "MAINTAINER" };
        const w = t[from..x.i];
        for (list) |k| if (std.ascii.eqlIgnoreCase(k, w)) {
            x.add(from, x.i, .keyword);
            if (std.mem.eql(u8, k, "RUN") or std.mem.eql(u8, k, "CMD") or std.mem.eql(u8, k, "ENTRYPOINT")) return x.shell(x.i);
            // The arguments are words, not commands.
            x.s.mode = .continued;
            const at = x.i;
            x.shell(at);
            if (std.ascii.eqlIgnoreCase(w, "FROM")) if (std.ascii.findIgnoreCasePos(t, at, " as ")) |as| x.insert(as + 1, as + 3, .keyword);
            return;
        };
        x.i = from;
        x.shell(from);
    }

    /// Puts a token between those already found.
    fn insert(x: *Scan, start: usize, end: usize, kind: Kind) void {
        if (x.n == x.out.len) {
            x.full = true;
            return;
        }
        var k = x.n;
        while (k > 0 and x.out[k - 1].start >= start) k -= 1;
        if (k > 0 and x.out[k - 1].end > start) return;
        if (k < x.n and x.out[k].start < end) return;
        std.mem.copyBackwards(Token, x.out[k + 1 .. x.n + 1], x.out[k..x.n]);
        x.out[k] = .{ .start = @intCast(start), .end = @intCast(end), .kind = kind };
        x.n += 1;
    }

    fn makefile(x: *Scan) void {
        const t = x.t;
        if ((t.len > 0 and t[0] == '\t') or x.s.mode != .code) {
            x.i = 0;
            while (x.i < t.len and (t[x.i] == '\t' or t[x.i] == '@' or t[x.i] == '-')) x.i += 1;
            x.make = true;
            return x.shell(x.i);
        }
        x.skipSpace();
        if (x.i < t.len and t[x.i] == '#') return x.take(t.len, .comment);
        const e = x.wordEnd("-");
        for ([_][]const u8{ "ifeq", "ifneq", "ifdef", "ifndef", "else", "endif", "include", "-include", "define", "endef", "export", "override", "vpath" }) |k| if (std.mem.eql(u8, t[x.i..e], k)) {
            x.take(e, .keyword);
            break;
        };
        const colon = std.mem.findScalarPos(u8, t, x.i, ':');
        const eq = std.mem.findScalarPos(u8, t, x.i, '=');
        if (colon != null and (eq == null or eq.? > colon.? + 1)) {
            if (std.mem.findScalar(u8, t[x.i..colon.?], '$') == null) x.take(colon.?, .function);
        } else if (eq) |q| {
            var k = q;
            while (k > x.i and std.mem.findScalar(u8, ":?+ \t", t[k - 1]) != null) k -= 1;
            x.take(k, .variable);
        }
        while (x.i < t.len) {
            const c = t[x.i];
            if (c == '$' and x.i + 1 < t.len) {
                const n = t[x.i + 1];
                const close: ?usize = if (n == '(') std.mem.findScalarPos(u8, t, x.i, ')') else if (n == '{') std.mem.findScalarPos(u8, t, x.i, '}') else x.i + 1;
                x.take((close orelse (t.len - 1)) + 1, .variable);
            } else if (c == '#') {
                return x.take(t.len, .comment);
            } else if (c == ':' or c == '=' or c == '?' or c == '+') {
                x.take(x.i + 1, .operator);
            } else x.i += 1;
        }
    }

    fn diff(x: *Scan) void {
        const t = x.t;
        if (t.len == 0) return;
        const kind: Kind = if (x.starts("+++") or x.starts("---") or x.starts("diff ") or x.starts("index ") or x.starts("new file") or x.starts("deleted file") or x.starts("rename "))
            .heading
        else switch (t[0]) {
            '+', '>' => .inserted,
            '-', '<' => .deleted,
            '@' => .preprocessor,
            '\\' => .comment,
            else => .plain,
        };
        x.take(t.len, kind);
    }

    fn latex(x: *Scan) void {
        const t = x.t;
        while (x.i < t.len) switch (t[x.i]) {
            '%' => return x.take(t.len, .comment),
            '\\' => {
                x.i += 1;
                var e = x.i;
                while (e < t.len and std.ascii.isAlphabetic(t[e])) e += 1;
                if (e == x.i) e = @min(x.i + 1, t.len);
                x.i -= 1;
                x.take(e, .keyword);
            },
            '$' => x.take(x.i + 1, .string),
            '{', '}', '[', ']' => x.take(x.i + 1, .punctuation),
            '&', '^', '_', '=', '+', '-' => x.take(x.i + 1, .operator),
            '0'...'9' => x.take(x.numberEnd(), .number),
            else => x.i += 1,
        };
    }

    fn markdown(x: *Scan) void {
        const t = x.t;
        x.skipSpace();
        const c0 = x.peek(0);
        var run: u8 = 0;
        while (x.i + run < t.len and t[x.i + run] == c0 and run < 200) run += 1;
        if (x.s.mode == .fence) {
            if (c0 == x.s.ch and run >= x.s.depth and std.mem.trim(u8, t[x.i + run ..], " \t").len == 0) {
                x.s = .{};
                return x.take(t.len, .punctuation);
            }
            x.i = 0;
            return x.take(t.len, .string);
        }
        if ((c0 == '`' or c0 == '~') and run >= 3) {
            x.s.mode = .fence;
            x.s.ch = c0;
            x.s.depth = run;
            return x.take(t.len, .punctuation);
        }
        if (c0 == '#' and run <= 6 and x.i + run < t.len and t[x.i + run] == ' ') return x.take(t.len, .heading);
        if (c0 == '>') x.take(x.i + 1, .punctuation) else if ((c0 == '-' or c0 == '*' or c0 == '+') and x.peek(1) == ' ') {
            x.take(x.i + 1, .punctuation);
        } else if (std.ascii.isDigit(c0)) {
            var k = x.i;
            while (k < t.len and std.ascii.isDigit(t[k])) k += 1;
            if (k < t.len and (t[k] == '.' or t[k] == ')')) x.take(k + 1, .punctuation);
        }
        var misses: u32 = 0;
        while (x.i < t.len) switch (t[x.i]) {
            '\\' => x.take(@min(x.i + 2, t.len), .escape),
            '`' => if (std.mem.findScalarPos(u8, t, x.i + 1, '`')) |e| x.take(e + 1, .string) else {
                x.i = t.len;
            },
            '*', '_' => |c| {
                const twice = x.peek(1) == c;
                const w: usize = if (twice) 2 else 1;
                const mark = t[x.i..][0..w];
                // A line full of single marks is not worth many searches.
                const e = if (misses < 16) std.mem.findPos(u8, t, x.i + w, mark) else null;
                if (e != null and e.? > x.i + w and t[x.i + w] != ' ') x.take(e.? + w, if (twice) .keyword else .type_name) else {
                    misses += 1;
                    x.i += w;
                }
            },
            '[' => if (std.mem.findPos(u8, t[0..@min(t.len, x.i + 300)], x.i, "](")) |e| {
                x.take(e + 1, .function);
                x.take((std.mem.findScalarPos(u8, t[0..@min(t.len, e + 4000)], e, ')') orelse (e + 1)) + 1, .property);
            } else {
                x.i += 1;
            },
            else => x.i += 1,
        };
    }
};

fn constantWord(w: []const u8) bool {
    for ([_][]const u8{ "true", "false", "null", "yes", "no", "on", "off" }) |k| if (std.ascii.eqlIgnoreCase(k, w)) return true;
    return false;
}

fn isNumber(w: []const u8) bool {
    if (w.len == 0) return false;
    var dots: u32 = 0;
    for (w) |c| {
        if (c == '.') dots += 1 else if (!std.ascii.isDigit(c) and c != '_') return false;
    }
    return dots <= 1 and std.ascii.isDigit(w[0]);
}

test {
    _ = @import("highlight_test.sig");
}

fn loweredInto(to: []u8, text: []const u8) []u8 {
    for (to[0..text.len], text) |*c, x| c.* = std.ascii.toLower(x);
    return to[0..text.len];
}
