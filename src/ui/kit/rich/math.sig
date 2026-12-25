//! LaTeX math: source to positioned glyphs, rules and stretched signs.
//!
//! `layout` reads a formula and fills the caller's workspace with pieces
//! relative to the formula's origin (left end of its baseline, y down).
//! Sizes come from a small font interface. Signs taller or wider than the
//! font's own come as `stretch` pieces with a box; `strokes` turns such a box
//! into lines, so any canvas that can draw a polyline can show them.
//!
//! An unknown command is drawn as its own source text and counted. Text that
//! does not fit the workspace or nests too deep is an error: show the source.
const std = @import("std");

pub const Error = error{ TooDeep, NodesFull, PiecesFull, CellsFull };
pub const NONE: u32 = 0xFFFF_FFFF;
pub const MAX_DEPTH = 48;

pub const Variant = enum(u8) { roman, italic, bold, bold_italic, sans, mono, double, script, fraktur, text };

pub const Metrics = struct { advance: f32, ascent: f32, descent: f32 };

pub const Font = struct {
    ctx: *anyopaque,
    /// One character. `cp` is the plain character; `alphabet` maps it to the
    /// Unicode mathematical letter for fonts that have those.
    glyph: *const fn (ctx: *anyopaque, cp: u21, variant: Variant, size: f32) Metrics,
    /// A run of ordinary text.
    text: *const fn (ctx: *anyopaque, s: []const u8, variant: Variant, size: f32) Metrics,
    /// Height of the font's minus sign and fraction bars over the baseline,
    /// and the thickness of lines, in em.
    axis: f32 = 0.25,
    thick: f32 = 0.045,
};

pub const PieceKind = enum(u8) {
    /// `cp` at baseline (x, y).
    glyph,
    /// `text` at baseline (x, y).
    text,
    /// The source of a command that is not known, at baseline (x, y).
    unknown,
    /// A filled box: top left (x, y), w by h.
    rule,
    /// Sign `cp` drawn to fill the box: top left (x, y), w by h.
    stretch,
    /// An outlined box.
    frame,
};

pub const Piece = struct {
    kind: PieceKind,
    variant: Variant = .roman,
    cp: u21 = 0,
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,
    size: f32 = 0,
    /// Thickness of the font's lines, in em.
    thick: f32 = 0.045,
    text: []const u8 = "",
    /// 0xRRGGBB plus 0xFF000000, or 0 for the text colour.
    color: u32 = 0,
};

pub const Box = struct {
    w: f32 = 0,
    ascent: f32 = 0,
    descent: f32 = 0,

    pub fn height(b: Box) f32 {
        return b.ascent + b.descent;
    }
};

pub const Result = struct {
    box: Box,
    pieces: []const Piece,
    /// Commands shown as source.
    unknown: u32,
};

const Class = enum(u8) { ord, op, bin, rel, open, close, punct, inner, none };
const NodeKind = enum(u8) { row, symbol, text, name, unknown, frac, sqrt, scripts, fence, sized, matrix, accent, wide, space, style, color, phantom, frame, stack, not, arrow };
const Style = enum(u8) {
    display,
    text,
    script,
    tiny,
    fn scale(s: Style) f32 {
        return switch (s) {
            .display, .text => 1,
            .script => 0.7,
            .tiny => 0.5,
        };
    }
    fn smaller(s: Style) Style {
        return switch (s) {
            .display, .text => .script,
            else => .tiny,
        };
    }
    fn inside(s: Style) Style {
        return switch (s) {
            .display => .text,
            else => s.smaller(),
        };
    }
};

pub const Node = struct {
    kind: NodeKind,
    class: Class = .ord,
    variant: Variant = .roman,
    /// Kind-dependent: limits, big, column style, rule on or off.
    flag: u8 = 0,
    cp: u21 = 0,
    cp2: u21 = 0,
    a: u32 = NONE,
    b: u32 = NONE,
    c: u32 = NONE,
    next: u32 = NONE,
    start: u32 = 0,
    end: u32 = 0,
    num: f32 = 0,
    text: []const u8 = "",
};

pub fn Workspace(comptime nodes: usize, comptime pieces: usize) type {
    return struct {
        nodes: [nodes]Node = undefined,
        pieces: [pieces]Piece = undefined,
        cells: [512]Box = undefined,

        pub fn storage(w: *@This()) Storage {
            return .{ .nodes = &w.nodes, .pieces = &w.pieces, .cells = &w.cells };
        }
    };
}
pub const Storage = struct { nodes: []Node, pieces: []Piece, cells: []Box };

pub const Options = struct {
    size: f32,
    display: bool = false,
    /// The formula is still arriving: hide an unfinished last command.
    partial: bool = false,
};

pub fn layout(s: Storage, src: []const u8, font: Font, o: Options) Error!Result {
    var p: Parser = .{ .s = src, .nodes = s.nodes, .partial = o.partial };
    var root = try p.row(0);
    // A closing mark without its partner is shown, not lost.
    while (p.i < src.len) {
        const from = p.i;
        if (src[p.i] == '}' or src[p.i] == '&') p.i += 1 else p.i = p.commandEnd();
        const at = try p.add(.{ .kind = .unknown, .start = @intCast(from), .end = @intCast(p.i) });
        const more = try p.row(0);
        p.nodes[root].next = at;
        p.nodes[at].next = more;
        root = try p.add(.{ .kind = .row, .a = root });
    }
    var l: Layout = .{ .src = src, .nodes = s.nodes, .out = s.pieces, .cells = s.cells, .font = font, .size = o.size };
    const box = try l.lay(root, if (o.display) .display else .text);
    return .{ .box = box, .pieces = s.pieces[0..l.n], .unknown = l.unknown };
}

// ── Symbols ──────────────────────────────────────────────────────────────

const Symbol = struct { u21, Class };
const symbols = std.StaticStringMap(Symbol).initComptime(.{
    // Greek
    .{ "alpha", .{ 0x3B1, .ord } },               .{ "beta", .{ 0x3B2, .ord } },               .{ "gamma", .{ 0x3B3, .ord } },               .{ "delta", .{ 0x3B4, .ord } },              .{ "epsilon", .{ 0x3F5, .ord } },
    .{ "varepsilon", .{ 0x3B5, .ord } },          .{ "zeta", .{ 0x3B6, .ord } },               .{ "eta", .{ 0x3B7, .ord } },                 .{ "theta", .{ 0x3B8, .ord } },              .{ "vartheta", .{ 0x3D1, .ord } },
    .{ "iota", .{ 0x3B9, .ord } },                .{ "kappa", .{ 0x3BA, .ord } },              .{ "varkappa", .{ 0x3F0, .ord } },            .{ "lambda", .{ 0x3BB, .ord } },             .{ "mu", .{ 0x3BC, .ord } },
    .{ "nu", .{ 0x3BD, .ord } },                  .{ "xi", .{ 0x3BE, .ord } },                 .{ "omicron", .{ 0x3BF, .ord } },             .{ "pi", .{ 0x3C0, .ord } },                 .{ "varpi", .{ 0x3D6, .ord } },
    .{ "rho", .{ 0x3C1, .ord } },                 .{ "varrho", .{ 0x3F1, .ord } },             .{ "sigma", .{ 0x3C3, .ord } },               .{ "varsigma", .{ 0x3C2, .ord } },           .{ "tau", .{ 0x3C4, .ord } },
    .{ "upsilon", .{ 0x3C5, .ord } },             .{ "phi", .{ 0x3D5, .ord } },                .{ "varphi", .{ 0x3C6, .ord } },              .{ "chi", .{ 0x3C7, .ord } },                .{ "psi", .{ 0x3C8, .ord } },
    .{ "omega", .{ 0x3C9, .ord } },               .{ "Gamma", .{ 0x393, .ord } },              .{ "Delta", .{ 0x394, .ord } },               .{ "Theta", .{ 0x398, .ord } },              .{ "Lambda", .{ 0x39B, .ord } },
    .{ "Xi", .{ 0x39E, .ord } },                  .{ "Pi", .{ 0x3A0, .ord } },                 .{ "Sigma", .{ 0x3A3, .ord } },               .{ "Upsilon", .{ 0x3A5, .ord } },            .{ "Phi", .{ 0x3A6, .ord } },
    .{ "Psi", .{ 0x3A8, .ord } },                 .{ "Omega", .{ 0x3A9, .ord } },
    // Binary operators
                 .{ "pm", .{ 0xB1, .bin } },                   .{ "mp", .{ 0x2213, .bin } },                .{ "times", .{ 0xD7, .bin } },
    .{ "div", .{ 0xF7, .bin } },                  .{ "cdot", .{ 0x22C5, .bin } },              .{ "ast", .{ 0x2217, .bin } },                .{ "star", .{ 0x22C6, .bin } },              .{ "circ", .{ 0x2218, .bin } },
    .{ "bullet", .{ 0x2219, .bin } },             .{ "cap", .{ 0x2229, .bin } },               .{ "cup", .{ 0x222A, .bin } },                .{ "sqcap", .{ 0x2293, .bin } },             .{ "sqcup", .{ 0x2294, .bin } },
    .{ "uplus", .{ 0x228E, .bin } },              .{ "wedge", .{ 0x2227, .bin } },             .{ "land", .{ 0x2227, .bin } },               .{ "vee", .{ 0x2228, .bin } },               .{ "lor", .{ 0x2228, .bin } },
    .{ "setminus", .{ 0x2216, .bin } },           .{ "smallsetminus", .{ 0x2216, .bin } },     .{ "oplus", .{ 0x2295, .bin } },              .{ "ominus", .{ 0x2296, .bin } },            .{ "otimes", .{ 0x2297, .bin } },
    .{ "oslash", .{ 0x2298, .bin } },             .{ "odot", .{ 0x2299, .bin } },              .{ "dagger", .{ 0x2020, .bin } },             .{ "ddagger", .{ 0x2021, .bin } },           .{ "amalg", .{ 0x2A3F, .bin } },
    .{ "diamond", .{ 0x22C4, .bin } },            .{ "wr", .{ 0x2240, .bin } },                .{ "ltimes", .{ 0x22C9, .bin } },             .{ "rtimes", .{ 0x22CA, .bin } },            .{ "triangleleft", .{ 0x25C1, .bin } },
    .{ "triangleright", .{ 0x25B7, .bin } },      .{ "boxplus", .{ 0x229E, .bin } },           .{ "boxtimes", .{ 0x22A0, .bin } },           .{ "bmod", .{ 0, .bin } },
    // Relations
                      .{ "leq", .{ 0x2264, .rel } },
    .{ "le", .{ 0x2264, .rel } },                 .{ "geq", .{ 0x2265, .rel } },               .{ "ge", .{ 0x2265, .rel } },                 .{ "leqslant", .{ 0x2A7D, .rel } },          .{ "geqslant", .{ 0x2A7E, .rel } },
    .{ "neq", .{ 0x2260, .rel } },                .{ "ne", .{ 0x2260, .rel } },                .{ "equiv", .{ 0x2261, .rel } },              .{ "sim", .{ 0x223C, .rel } },               .{ "simeq", .{ 0x2243, .rel } },
    .{ "approx", .{ 0x2248, .rel } },             .{ "cong", .{ 0x2245, .rel } },              .{ "doteq", .{ 0x2250, .rel } },              .{ "propto", .{ 0x221D, .rel } },            .{ "asymp", .{ 0x224D, .rel } },
    .{ "ll", .{ 0x226A, .rel } },                 .{ "gg", .{ 0x226B, .rel } },                .{ "prec", .{ 0x227A, .rel } },               .{ "succ", .{ 0x227B, .rel } },              .{ "preceq", .{ 0x2AAF, .rel } },
    .{ "succeq", .{ 0x2AB0, .rel } },             .{ "subset", .{ 0x2282, .rel } },            .{ "supset", .{ 0x2283, .rel } },             .{ "subseteq", .{ 0x2286, .rel } },          .{ "supseteq", .{ 0x2287, .rel } },
    .{ "subsetneq", .{ 0x228A, .rel } },          .{ "supsetneq", .{ 0x228B, .rel } },         .{ "nsubseteq", .{ 0x2288, .rel } },          .{ "sqsubseteq", .{ 0x2291, .rel } },        .{ "sqsupseteq", .{ 0x2292, .rel } },
    .{ "in", .{ 0x2208, .rel } },                 .{ "ni", .{ 0x220B, .rel } },                .{ "notin", .{ 0x2209, .rel } },              .{ "vdash", .{ 0x22A2, .rel } },             .{ "dashv", .{ 0x22A3, .rel } },
    .{ "models", .{ 0x22A8, .rel } },             .{ "vDash", .{ 0x22A8, .rel } },             .{ "perp", .{ 0x27C2, .rel } },               .{ "mid", .{ 0x2223, .rel } },               .{ "nmid", .{ 0x2224, .rel } },
    .{ "parallel", .{ 0x2225, .rel } },           .{ "nparallel", .{ 0x2226, .rel } },         .{ "bowtie", .{ 0x22C8, .rel } },             .{ "smile", .{ 0x2323, .rel } },             .{ "frown", .{ 0x2322, .rel } },
    .{ "lesssim", .{ 0x2272, .rel } },            .{ "gtrsim", .{ 0x2273, .rel } },            .{ "triangleq", .{ 0x225C, .rel } },          .{ "coloneqq", .{ 0x2254, .rel } },          .{ "colon", .{ ':', .punct } },
    .{ "lt", .{ '<', .rel } },                    .{ "gt", .{ '>', .rel } },
    // Arrows
                      .{ "to", .{ 0x2192, .rel } },                 .{ "rightarrow", .{ 0x2192, .rel } },        .{ "leftarrow", .{ 0x2190, .rel } },
    .{ "gets", .{ 0x2190, .rel } },               .{ "leftrightarrow", .{ 0x2194, .rel } },    .{ "Rightarrow", .{ 0x21D2, .rel } },         .{ "Leftarrow", .{ 0x21D0, .rel } },         .{ "Leftrightarrow", .{ 0x21D4, .rel } },
    .{ "implies", .{ 0x27F9, .rel } },            .{ "impliedby", .{ 0x27F8, .rel } },         .{ "iff", .{ 0x27FA, .rel } },                .{ "mapsto", .{ 0x21A6, .rel } },            .{ "longmapsto", .{ 0x27FC, .rel } },
    .{ "longrightarrow", .{ 0x27F6, .rel } },     .{ "longleftarrow", .{ 0x27F5, .rel } },     .{ "longleftrightarrow", .{ 0x27F7, .rel } }, .{ "Longrightarrow", .{ 0x27F9, .rel } },    .{ "Longleftarrow", .{ 0x27F8, .rel } },
    .{ "Longleftrightarrow", .{ 0x27FA, .rel } }, .{ "uparrow", .{ 0x2191, .rel } },           .{ "downarrow", .{ 0x2193, .rel } },          .{ "updownarrow", .{ 0x2195, .rel } },       .{ "Uparrow", .{ 0x21D1, .rel } },
    .{ "Downarrow", .{ 0x21D3, .rel } },          .{ "nearrow", .{ 0x2197, .rel } },           .{ "searrow", .{ 0x2198, .rel } },            .{ "swarrow", .{ 0x2199, .rel } },           .{ "nwarrow", .{ 0x2196, .rel } },
    .{ "hookrightarrow", .{ 0x21AA, .rel } },     .{ "hookleftarrow", .{ 0x21A9, .rel } },     .{ "rightharpoonup", .{ 0x21C0, .rel } },     .{ "rightharpoondown", .{ 0x21C1, .rel } },  .{ "leftharpoonup", .{ 0x21BC, .rel } },
    .{ "leftharpoondown", .{ 0x21BD, .rel } },    .{ "rightleftharpoons", .{ 0x21CC, .rel } }, .{ "leadsto", .{ 0x21DD, .rel } },            .{ "twoheadrightarrow", .{ 0x21A0, .rel } }, .{ "rightleftarrows", .{ 0x21C4, .rel } },
    // Large operators
    .{ "sum", .{ 0x2211, .op } },                 .{ "prod", .{ 0x220F, .op } },               .{ "coprod", .{ 0x2210, .op } },              .{ "int", .{ 0x222B, .op } },                .{ "iint", .{ 0x222C, .op } },
    .{ "iiint", .{ 0x222D, .op } },               .{ "oint", .{ 0x222E, .op } },               .{ "oiint", .{ 0x222F, .op } },               .{ "bigcup", .{ 0x22C3, .op } },             .{ "bigcap", .{ 0x22C2, .op } },
    .{ "bigvee", .{ 0x22C1, .op } },              .{ "bigwedge", .{ 0x22C0, .op } },           .{ "bigoplus", .{ 0x2A01, .op } },            .{ "bigotimes", .{ 0x2A02, .op } },          .{ "bigodot", .{ 0x2A00, .op } },
    .{ "biguplus", .{ 0x2A04, .op } },            .{ "bigsqcup", .{ 0x2A06, .op } },
    // Everything else
              .{ "infty", .{ 0x221E, .ord } },              .{ "partial", .{ 0x2202, .ord } },           .{ "nabla", .{ 0x2207, .ord } },
    .{ "forall", .{ 0x2200, .ord } },             .{ "exists", .{ 0x2203, .ord } },            .{ "nexists", .{ 0x2204, .ord } },            .{ "neg", .{ 0xAC, .ord } },                 .{ "lnot", .{ 0xAC, .ord } },
    .{ "emptyset", .{ 0x2205, .ord } },           .{ "varnothing", .{ 0x2205, .ord } },        .{ "Re", .{ 0x211C, .ord } },                 .{ "Im", .{ 0x2111, .ord } },                .{ "ell", .{ 0x2113, .ord } },
    .{ "hbar", .{ 0x210F, .ord } },               .{ "hslash", .{ 0x210F, .ord } },            .{ "aleph", .{ 0x2135, .ord } },              .{ "beth", .{ 0x2136, .ord } },              .{ "wp", .{ 0x2118, .ord } },
    .{ "imath", .{ 0x131, .ord } },               .{ "jmath", .{ 0x237, .ord } },              .{ "angle", .{ 0x2220, .ord } },              .{ "measuredangle", .{ 0x2221, .ord } },     .{ "triangle", .{ 0x25B3, .ord } },
    .{ "square", .{ 0x25A1, .ord } },             .{ "Box", .{ 0x25A1, .ord } },               .{ "blacksquare", .{ 0x25A0, .ord } },        .{ "qed", .{ 0x25A1, .ord } },               .{ "top", .{ 0x22A4, .ord } },
    .{ "bot", .{ 0x22A5, .ord } },                .{ "prime", .{ 0x2032, .ord } },             .{ "degree", .{ 0xB0, .ord } },               .{ "surd", .{ 0x221A, .ord } },              .{ "sharp", .{ 0x266F, .ord } },
    .{ "flat", .{ 0x266D, .ord } },               .{ "natural", .{ 0x266E, .ord } },           .{ "clubsuit", .{ 0x2663, .ord } },           .{ "diamondsuit", .{ 0x2662, .ord } },       .{ "heartsuit", .{ 0x2661, .ord } },
    .{ "spadesuit", .{ 0x2660, .ord } },          .{ "checkmark", .{ 0x2713, .ord } },         .{ "bigstar", .{ 0x2605, .ord } },            .{ "therefore", .{ 0x2234, .rel } },         .{ "because", .{ 0x2235, .rel } },
    .{ "ldots", .{ 0x2026, .inner } },            .{ "dots", .{ 0x2026, .inner } },            .{ "dotsc", .{ 0x2026, .inner } },            .{ "cdots", .{ 0x22EF, .inner } },           .{ "dotsb", .{ 0x22EF, .inner } },
    .{ "vdots", .{ 0x22EE, .ord } },              .{ "ddots", .{ 0x22F1, .inner } },           .{ "S", .{ 0xA7, .ord } },                    .{ "P", .{ 0xB6, .ord } },                   .{ "pounds", .{ 0xA3, .ord } },
    .{ "dag", .{ 0x2020, .bin } },                .{ "backslash", .{ '\\', .ord } },           .{ "R", .{ 0x211D, .ord } },                  .{ "N", .{ 0x2115, .ord } },                 .{ "Z", .{ 0x2124, .ord } },
    // Delimiters by name
    .{ "langle", .{ 0x27E8, .open } },            .{ "rangle", .{ 0x27E9, .close } },          .{ "lfloor", .{ 0x230A, .open } },            .{ "rfloor", .{ 0x230B, .close } },          .{ "lceil", .{ 0x2308, .open } },
    .{ "rceil", .{ 0x2309, .close } },            .{ "lbrace", .{ '{', .open } },              .{ "rbrace", .{ '}', .close } },              .{ "lbrack", .{ '[', .open } },              .{ "rbrack", .{ ']', .close } },
    .{ "vert", .{ '|', .ord } },                  .{ "Vert", .{ 0x2016, .ord } },              .{ "lvert", .{ '|', .open } },                .{ "rvert", .{ '|', .close } },              .{ "lVert", .{ 0x2016, .open } },
    .{ "rVert", .{ 0x2016, .close } },            .{ "lgroup", .{ '(', .open } },              .{ "rgroup", .{ ')', .close } },
});

/// Operator names; true when scripts become limits in display style.
const functions = std.StaticStringMap(bool).initComptime(.{
    .{ "sin", false },  .{ "cos", false },  .{ "tan", false },  .{ "cot", false },  .{ "sec", false }, .{ "csc", false },   .{ "arcsin", false }, .{ "arccos", false }, .{ "arctan", false },
    .{ "sinh", false }, .{ "cosh", false }, .{ "tanh", false }, .{ "coth", false }, .{ "exp", false }, .{ "log", false },   .{ "ln", false },     .{ "lg", false },     .{ "arg", false },
    .{ "deg", false },  .{ "dim", false },  .{ "hom", false },  .{ "ker", false },  .{ "lim", true },  .{ "liminf", true }, .{ "limsup", true },  .{ "max", true },     .{ "min", true },
    .{ "sup", true },   .{ "inf", true },   .{ "det", true },   .{ "gcd", true },   .{ "Pr", true },   .{ "argmax", true }, .{ "argmin", true },  .{ "injlim", true },  .{ "projlim", true },
});

const Accent = struct { u21, bool };
/// Sign, and whether it is as wide as what it covers.
const accents = std.StaticStringMap(Accent).initComptime(.{
    .{ "hat", .{ 0x2C6, false } },                .{ "check", .{ 0x2C7, false } },     .{ "tilde", .{ 0x2DC, false } },      .{ "acute", .{ 0xB4, false } },           .{ "grave", .{ '`', false } },
    .{ "dot", .{ 0x2D9, false } },                .{ "ddot", .{ 0xA8, false } },       .{ "breve", .{ 0x2D8, false } },      .{ "bar", .{ 0xAF, false } },             .{ "vec", .{ 0x2192, false } },
    .{ "mathring", .{ 0x2DA, false } },           .{ "dddot", .{ 0x20DB, false } },    .{ "widehat", .{ 0x2C6, true } },     .{ "widetilde", .{ 0x2DC, true } },       .{ "overline", .{ 0xAF, true } },
    .{ "underline", .{ '_', true } },             .{ "overbrace", .{ 0x23DE, true } }, .{ "underbrace", .{ 0x23DF, true } }, .{ "overrightarrow", .{ 0x2192, true } }, .{ "overleftarrow", .{ 0x2190, true } },
    .{ "overleftrightarrow", .{ 0x2194, true } },
});

const variants = std.StaticStringMap(Variant).initComptime(.{
    .{ "mathrm", .roman },         .{ "mathbf", .bold },       .{ "mathit", .italic },    .{ "mathsf", .sans },            .{ "mathtt", .mono },    .{ "mathbb", .double },
    .{ "mathcal", .script },       .{ "mathscr", .script },    .{ "mathfrak", .fraktur }, .{ "boldsymbol", .bold_italic }, .{ "bm", .bold_italic }, .{ "pmb", .bold_italic },
    .{ "mathbfit", .bold_italic }, .{ "mathnormal", .italic }, .{ "mathbbm", .double },   .{ "Bbb", .double },
});
const text_commands = std.StaticStringMap(Variant).initComptime(.{
    .{ "text", .text }, .{ "textrm", .text }, .{ "textnormal", .text }, .{ "textbf", .bold }, .{ "textit", .italic }, .{ "textsf", .sans }, .{ "texttt", .mono },
    .{ "mbox", .text }, .{ "hbox", .text },   .{ "textup", .text },     .{ "emph", .italic },
});
const switches = std.StaticStringMap(Variant).initComptime(.{
    .{ "rm", .roman }, .{ "bf", .bold }, .{ "it", .italic }, .{ "sf", .sans }, .{ "tt", .mono }, .{ "cal", .script },
});
const spaces = std.StaticStringMap(f32).initComptime(.{
    .{ ",", 3.0 / 18.0 },  .{ "thinspace", 3.0 / 18.0 },     .{ ":", 4.0 / 18.0 }, .{ ">", 4.0 / 18.0 }, .{ "medspace", 4.0 / 18.0 }, .{ ";", 5.0 / 18.0 }, .{ "thickspace", 5.0 / 18.0 },
    .{ "!", -3.0 / 18.0 }, .{ "negthinspace", -3.0 / 18.0 }, .{ " ", 0.25 },       .{ "enspace", 0.5 },  .{ "enskip", 0.5 },          .{ "quad", 1.0 },     .{ "qquad", 2.0 },
    .{ "space", 0.25 },    .{ "nobreakspace", 0.25 },
});
const styles = std.StaticStringMap(Style).initComptime(.{
    .{ "displaystyle", .display }, .{ "textstyle", .text }, .{ "scriptstyle", .script }, .{ "scriptscriptstyle", .tiny },
});
const sizes = std.StaticStringMap(f32).initComptime(.{
    .{ "big", 1.2 },  .{ "Big", 1.8 },  .{ "bigg", 2.4 },  .{ "Bigg", 3.0 },  .{ "bigl", 1.2 }, .{ "Bigl", 1.8 }, .{ "biggl", 2.4 }, .{ "Biggl", 3.0 },
    .{ "bigr", 1.2 }, .{ "Bigr", 1.8 }, .{ "biggr", 2.4 }, .{ "Biggr", 3.0 }, .{ "bigm", 1.2 }, .{ "Bigm", 1.8 }, .{ "biggm", 2.4 }, .{ "Biggm", 3.0 },
});

const Env = struct { left: u21 = 0, right: u21 = 0, cols: Cols = .center, small: bool = false };
const Cols = enum(u8) { center, left, right_left, spec };
const environments = std.StaticStringMap(Env).initComptime([_]struct { []const u8, Env }{
    .{ "matrix", .{} },
    .{ "pmatrix", .{ .left = '(', .right = ')' } },
    .{ "bmatrix", .{ .left = '[', .right = ']' } },
    .{ "Bmatrix", .{ .left = '{', .right = '}' } },
    .{ "vmatrix", .{ .left = '|', .right = '|' } },
    .{ "Vmatrix", .{ .left = 0x2016, .right = 0x2016 } },
    .{ "smallmatrix", .{ .small = true } },
    .{ "cases", .{ .left = '{', .cols = .left } },
    .{ "dcases", .{ .left = '{', .cols = .left } },
    .{ "rcases", .{ .right = '}', .cols = .left } },
    .{ "aligned", .{ .cols = .right_left } },
    .{ "align", .{ .cols = .right_left } },
    .{ "align*", .{ .cols = .right_left } },
    .{ "eqnarray", .{ .cols = .right_left } },
    .{ "eqnarray*", .{ .cols = .right_left } },
    .{ "split", .{ .cols = .right_left } },
    .{ "alignat", .{ .cols = .right_left } },
    .{ "alignat*", .{ .cols = .right_left } },
    .{ "alignedat", .{ .cols = .right_left } },
    .{ "flalign", .{ .cols = .right_left } },
    .{ "gathered", .{} },
    .{ "gather", .{} },
    .{ "gather*", .{} },
    .{ "multline", .{} },
    .{ "multline*", .{} },
    .{ "equation", .{} },
    .{ "equation*", .{} },
    .{ "displaymath", .{} },
    .{ "math", .{} },
    .{ "array", .{ .cols = .spec } },
});

/// Whether rows of this environment are set in display style.
fn isDisplayEnv(name: []const u8) bool {
    return switch (environments.get(name).?.cols) {
        .right_left => true,
        .center => std.mem.startsWith(u8, name, "gather") or std.mem.startsWith(u8, name, "mult") or std.mem.startsWith(u8, name, "eq") or name[0] == 'd',
        else => name[0] == 'd',
    };
}

const colors = std.StaticStringMap(u32).initComptime(.{
    .{ "red", 0xFFE5484D },  .{ "blue", 0xFF5B9DFF }, .{ "green", 0xFF46A758 },   .{ "orange", 0xFFF5A524 }, .{ "purple", 0xFFA970FF }, .{ "violet", 0xFFA970FF },
    .{ "cyan", 0xFF35C5D0 }, .{ "teal", 0xFF12A594 }, .{ "magenta", 0xFFE93D82 }, .{ "pink", 0xFFF178B6 },   .{ "yellow", 0xFFE2C541 }, .{ "brown", 0xFFAD7F58 },
    .{ "gray", 0xFF9BA1A6 }, .{ "grey", 0xFF9BA1A6 }, .{ "lime", 0xFF99D52A },    .{ "black", 0 },           .{ "white", 0xFFFFFFFF },
});

fn colorOf(name: []const u8) u32 {
    if (colors.get(name)) |c| return c;
    const hex = std.mem.trimStart(u8, name, "#");
    if (hex.len == 6) if (std.fmt.parseInt(u32, hex, 16)) |v| return 0xFF000000 | v else |_| {};
    return 0;
}

// ── Reading ──────────────────────────────────────────────────────────────

fn decode(s: []const u8) struct { cp: u21, len: u8 } {
    const n = std.unicode.utf8ByteSequenceLength(s[0]) catch return .{ .cp = 0xFFFD, .len = 1 };
    if (s.len < n) return .{ .cp = 0xFFFD, .len = 1 };
    return .{ .cp = std.unicode.utf8Decode(s[0..n]) catch return .{ .cp = 0xFFFD, .len = 1 }, .len = n };
}

fn classOf(cp: u21) Class {
    return switch (cp) {
        '+', '-', '*', 0xB1, 0xD7, 0xF7, 0x22C5, 0x2217, 0x2212, 0x2227, 0x2228, 0x2229, 0x222A, 0x2295...0x2299 => .bin,
        '=', '<', '>', ':', 0x2190...0x21FF, 0x2208...0x220D, 0x2223...0x2226, 0x223C...0x226F, 0x2282...0x228B, 0x27F5...0x27FF => .rel,
        '(', '[', 0x27E8, 0x230A, 0x2308 => .open,
        ')', ']', '!', '?', 0x27E9, 0x230B, 0x2309 => .close,
        ',', ';' => .punct,
        0x2211, 0x220F, 0x2210, 0x222B...0x2230, 0x22C0...0x22C3 => .op,
        else => .ord,
    };
}

const Parser = struct {
    s: []const u8,
    i: usize = 0,
    nodes: []Node,
    n: u32 = 0,
    depth: u32 = 0,
    variant: ?Variant = null,
    partial: bool,

    fn add(p: *Parser, n: Node) Error!u32 {
        if (p.n == p.nodes.len) return error.NodesFull;
        p.nodes[p.n] = n;
        p.n += 1;
        return p.n - 1;
    }

    fn skip(p: *Parser) void {
        while (p.i < p.s.len) switch (p.s[p.i]) {
            ' ', '\t', '\r', '\n' => p.i += 1,
            '%' => p.i = std.mem.findScalarPos(u8, p.s, p.i, '\n') orelse p.s.len,
            else => return,
        };
    }

    fn commandEnd(p: *Parser) usize {
        var e = p.i + 1;
        while (e < p.s.len and std.ascii.isAlphabetic(p.s[e])) e += 1;
        if (e == p.i + 1 and e < p.s.len) e += decode(p.s[e..]).len;
        return @min(e, p.s.len);
    }

    fn nextIs(p: *Parser, name: []const u8) bool {
        if (p.i >= p.s.len or p.s[p.i] != '\\') return false;
        return std.mem.eql(u8, p.s[p.i + 1 .. p.commandEnd()], name);
    }

    /// Whether the text at `i` ends the current row.
    fn atEnd(p: *Parser, close: u8) bool {
        if (p.i >= p.s.len) return true;
        const c = p.s[p.i];
        if (c == '}' or c == '&' or (close != 0 and c == close)) return true;
        if (c != '\\') return false;
        const name = p.s[p.i + 1 .. p.commandEnd()];
        for ([_][]const u8{ "\\", "right", "end", "cr", "middle", "tabularnewline" }) |e| if (std.mem.eql(u8, e, name)) return true;
        return false;
    }

    /// Atoms up to a mark that belongs to the caller. Returns a row node.
    fn row(p: *Parser, close: u8) Error!u32 {
        p.depth += 1;
        defer p.depth -= 1;
        if (p.depth > MAX_DEPTH) return error.TooDeep;
        const keep = p.variant;
        defer p.variant = keep;
        const at = try p.add(.{ .kind = .row, .class = .ord });
        var last: u32 = NONE;
        while (true) {
            p.skip();
            if (p.atEnd(close)) break;
            // {a \over b}
            const infix: ?u8 = if (p.nextIs("over")) 1 else if (p.nextIs("atop")) 0 else if (p.nextIs("choose")) 2 else null;
            if (infix) |how| {
                p.i = p.commandEnd();
                const den = try p.row(close);
                const num = try p.add(.{ .kind = .row, .a = p.nodes[at].a });
                p.nodes[at].a = try p.add(.{ .kind = .frac, .class = .inner, .a = num, .b = den, .flag = @intFromBool(how == 1), .cp = if (how == 2) '(' else 0, .cp2 = if (how == 2) ')' else 0 });
                return at;
            }
            var x = (try p.atom()) orelse continue;
            x = try p.scripts(x);
            if (last == NONE) p.nodes[at].a = x else p.nodes[last].next = x;
            last = x;
        }
        return at;
    }

    fn scripts(p: *Parser, base: u32) Error!u32 {
        var sup: u32 = NONE;
        var sub: u32 = NONE;
        var primes: u32 = 0;
        const b = p.nodes[base];
        // 1 below and above in display style, 2 always, 0 never.
        var limits: u8 = switch (b.kind) {
            .symbol => if (b.class == .op and !(b.cp >= 0x222B and b.cp <= 0x2230)) 1 else 0,
            .name, .stack => b.flag,
            .wide => if (b.cp == 0x23DE or b.cp == 0x23DF) 2 else 0,
            else => 0,
        };
        while (true) {
            p.skip();
            if (p.i >= p.s.len) break;
            const c = p.s[p.i];
            if (c == '\'') {
                primes += 1;
                p.i += 1;
                continue;
            }
            if (p.nextIs("limits")) {
                limits = 2;
                p.i = p.commandEnd();
                continue;
            }
            if (p.nextIs("nolimits")) {
                limits = 0;
                p.i = p.commandEnd();
                continue;
            }
            if (c != '^' and c != '_') break;
            const slot = if (c == '^') &sup else &sub;
            // A second script starts a new base, as a mistake that shows.
            if (slot.* != NONE) break;
            p.i += 1;
            slot.* = try p.arg();
        }
        if (primes > 0) {
            const r = try p.add(.{ .kind = .row });
            var last: u32 = NONE;
            for (0..@min(primes, 8)) |_| {
                const x = try p.add(.{ .kind = .symbol, .cp = 0x2032 });
                if (last == NONE) p.nodes[r].a = x else p.nodes[last].next = x;
                last = x;
            }
            if (sup != NONE) p.nodes[last].next = sup;
            sup = r;
        }
        if (sup == NONE and sub == NONE) return base;
        return p.add(.{ .kind = .scripts, .class = b.class, .a = base, .b = sup, .c = sub, .flag = limits });
    }

    /// One argument: a group, a command, or a character.
    fn arg(p: *Parser) Error!u32 {
        p.depth += 1;
        defer p.depth -= 1;
        if (p.depth > MAX_DEPTH) return error.TooDeep;
        p.skip();
        if (p.i >= p.s.len or p.atEnd(0)) return p.add(.{ .kind = .row });
        if (p.s[p.i] == '{') return p.group();
        // Digits come one at a time: x^10 is x to the 1, then 0.
        const x = (try p.atom()) orelse return p.add(.{ .kind = .row });
        return p.add(.{ .kind = .row, .a = x });
    }

    fn group(p: *Parser) Error!u32 {
        p.i += 1;
        const r = try p.row(0);
        while (p.i < p.s.len and p.s[p.i] != '}') {
            // `&` or \right inside a plain group: show it and go on.
            const from = p.i;
            p.i = if (p.s[p.i] == '\\') p.commandEnd() else p.i + 1;
            const bad = try p.add(.{ .kind = .unknown, .start = @intCast(from), .end = @intCast(p.i) });
            const more = try p.row(0);
            const inner = try p.add(p.nodes[r]);
            p.nodes[inner].next = bad;
            p.nodes[bad].next = more;
            p.nodes[r] = .{ .kind = .row, .a = inner };
        }
        if (p.i < p.s.len) p.i += 1;
        return r;
    }

    /// The raw text of `{...}`, or of one character.
    fn rawArg(p: *Parser) struct { u32, u32 } {
        p.skip();
        if (p.i >= p.s.len) return .{ @intCast(p.i), @intCast(p.i) };
        if (p.s[p.i] != '{') {
            const from = p.i;
            p.i = if (p.s[p.i] == '\\') p.commandEnd() else @min(p.s.len, p.i + decode(p.s[p.i..]).len);
            return .{ @intCast(from), @intCast(p.i) };
        }
        const from = p.i + 1;
        var level: u32 = 0;
        while (p.i < p.s.len) : (p.i += 1) switch (p.s[p.i]) {
            '\\' => p.i += 1,
            '{' => level += 1,
            '}' => {
                level -= 1;
                if (level == 0) {
                    p.i += 1;
                    return .{ @intCast(from), @intCast(p.i - 1) };
                }
            },
            else => {},
        };
        p.i = p.s.len;
        return .{ @intCast(from), @intCast(p.i) };
    }

    fn optional(p: *Parser) ?struct { u32, u32 } {
        p.skip();
        if (p.i >= p.s.len or p.s[p.i] != '[') return null;
        const e = std.mem.findScalarPos(u8, p.s[0..@min(p.s.len, p.i + 200)], p.i, ']') orelse return null;
        const from = p.i + 1;
        p.i = e + 1;
        return .{ @intCast(from), @intCast(e) };
    }

    fn delimiter(p: *Parser) u21 {
        p.skip();
        if (p.i >= p.s.len) return 0;
        const c = p.s[p.i];
        if (c == '\\') {
            const e = p.commandEnd();
            const name = p.s[p.i + 1 .. e];
            p.i = e;
            if (std.mem.eql(u8, name, "{")) return '{';
            if (std.mem.eql(u8, name, "}")) return '}';
            if (std.mem.eql(u8, name, "|")) return 0x2016;
            if (symbols.get(name)) |s| return s[0];
            return 0;
        }
        const d = decode(p.s[p.i..]);
        p.i += d.len;
        return switch (d.cp) {
            '.' => 0,
            '<' => 0x27E8,
            '>' => 0x27E9,
            else => d.cp,
        };
    }

    fn atom(p: *Parser) Error!?u32 {
        const c = p.s[p.i];
        switch (c) {
            '{' => {
                const r = try p.group();
                return r;
            },
            '\\' => return p.command(),
            '~' => {
                p.i += 1;
                return try p.add(.{ .kind = .space, .class = .none, .num = 0.25 });
            },
            '^', '_' => return try p.add(.{ .kind = .row }),
            '$' => {
                p.i += 1;
                return null;
            },
            else => {},
        }
        const d = decode(p.s[p.i..]);
        p.i += d.len;
        var n: Node = .{ .kind = .symbol, .cp = d.cp, .class = classOf(d.cp) };
        if (std.ascii.isAlphabetic(c)) {
            n.variant = p.variant orelse .italic;
        } else {
            n.variant = p.variant orelse .roman;
            if (n.variant == .italic) n.variant = .roman;
            if (c == '-') n.cp = 0x2212;
            if (c == '*') n.cp = 0x2217;
        }
        return try p.add(n);
    }

    fn command(p: *Parser) Error!?u32 {
        const from = p.i;
        const e = p.commandEnd();
        const name = p.s[from + 1 .. e];
        p.i = e;
        if (symbols.get(name)) |s| {
            if (s[0] == 0) return try p.add(.{ .kind = .name, .class = .bin, .text = "mod" });
            const greek = s[0] >= 0x3B1 and s[0] <= 0x3F5;
            const v: Variant = if (p.variant) |v| (if (v == .italic or v == .bold_italic or v == .bold) v else .roman) else if (greek) .italic else .roman;
            return try p.add(.{ .kind = .symbol, .cp = s[0], .class = s[1], .variant = if (greek or v != .italic) v else .roman });
        }
        if (functions.get(name)) |lim| {
            const shown = if (std.mem.eql(u8, name, "limsup")) "lim sup" else if (std.mem.eql(u8, name, "liminf")) "lim inf" else if (std.mem.eql(u8, name, "argmax")) "arg max" else if (std.mem.eql(u8, name, "argmin")) "arg min" else name;
            return try p.add(.{ .kind = .name, .class = .op, .text = shown, .flag = @intFromBool(lim) });
        }
        if (spaces.get(name)) |w| return try p.add(.{ .kind = .space, .class = .none, .num = w });
        if (accents.get(name)) |a| {
            const x = try p.arg();
            return try p.add(.{ .kind = if (a[1]) .wide else .accent, .cp = a[0], .a = x });
        }
        if (variants.get(name)) |v| {
            const keep = p.variant;
            p.variant = v;
            defer p.variant = keep;
            return try p.arg();
        }
        if (text_commands.get(name)) |v| {
            const r = p.rawArg();
            return try p.add(.{ .kind = .text, .variant = v, .start = r[0], .end = r[1] });
        }
        if (switches.get(name)) |v| {
            p.variant = v;
            return null;
        }
        if (styles.get(name)) |s| return try p.add(.{ .kind = .style, .class = .none, .flag = @backingInt(s) });
        if (sizes.get(name)) |h| {
            const cp = p.delimiter();
            const last = name[name.len - 1];
            return try p.add(.{ .kind = .sized, .cp = cp, .num = h, .class = switch (last) {
                'l' => .open,
                'r' => .close,
                'm' => .rel,
                else => .ord,
            } });
        }
        if (name.len == 1) switch (name[0]) {
            '{' => return try p.add(.{ .kind = .symbol, .cp = '{', .class = .open }),
            '}' => return try p.add(.{ .kind = .symbol, .cp = '}', .class = .close }),
            '|' => return try p.add(.{ .kind = .symbol, .cp = 0x2016 }),
            '%', '#', '&', '_', '$' => return try p.add(.{ .kind = .symbol, .cp = name[0] }),
            '\n', '\t', '\r' => return try p.add(.{ .kind = .space, .class = .none, .num = 0.25 }),
            '(', ')', '[', ']' => return null,
            else => {},
        };
        const Id = enum { frac, dfrac, tfrac, cfrac, binom, dbinom, tbinom, sqrt, left, begin, operatorname, stackrel, overset, underset, not, phantom, hphantom, vphantom, boxed, fbox, textcolor, color, substack, xrightarrow, xleftarrow, pmod, mod, tag, label, nonumber, notag, hline, mathop, mathbin, mathrel, mathord, mathopen, mathclose, mathpunct, mathinner, hspace, limits, nolimits, relax, mathstrut, strut };
        const id = std.meta.stringToEnum(Id, name) orelse {
            if (p.partial and p.i >= p.s.len) return null;
            return try p.add(.{ .kind = .unknown, .start = @intCast(from), .end = @intCast(e) });
        };
        switch (id) {
            .frac, .dfrac, .tfrac, .cfrac => {
                const a = try p.arg();
                const b = try p.arg();
                const f = try p.add(.{ .kind = .frac, .class = .inner, .a = a, .b = b, .flag = 1 });
                return switch (id) {
                    .dfrac, .cfrac => try p.styled(f, .display),
                    .tfrac => try p.styled(f, .text),
                    else => f,
                };
            },
            .binom, .dbinom, .tbinom => {
                const a = try p.arg();
                const b = try p.arg();
                const f = try p.add(.{ .kind = .frac, .class = .inner, .a = a, .b = b, .cp = '(', .cp2 = ')' });
                return switch (id) {
                    .dbinom => try p.styled(f, .display),
                    .tbinom => try p.styled(f, .text),
                    else => f,
                };
            },
            .sqrt => {
                p.skip();
                var index: u32 = NONE;
                if (p.i < p.s.len and p.s[p.i] == '[') {
                    p.i += 1;
                    index = try p.row(']');
                    if (p.i < p.s.len and p.s[p.i] == ']') p.i += 1;
                }
                const body = try p.arg();
                return try p.add(.{ .kind = .sqrt, .a = body, .b = index });
            },
            .left => {
                const l = p.delimiter();
                const at = try p.add(.{ .kind = .fence, .class = .inner, .cp = l });
                var last = try p.row(0);
                p.nodes[at].a = last;
                while (p.nextIs("middle")) {
                    p.i = p.commandEnd();
                    const m = try p.add(.{ .kind = .sized, .class = .rel, .cp = p.delimiter(), .flag = 1 });
                    p.nodes[last].next = m;
                    last = try p.row(0);
                    p.nodes[m].next = last;
                }
                if (p.nextIs("right")) {
                    p.i = p.commandEnd();
                    p.nodes[at].cp2 = p.delimiter();
                }
                return at;
            },
            .begin => return try p.environment(from),
            .operatorname => {
                const star = p.i < p.s.len and p.s[p.i] == '*';
                if (star) p.i += 1;
                const r = p.rawArg();
                return try p.add(.{ .kind = .name, .class = .op, .text = p.s[r[0]..r[1]], .flag = @intFromBool(star) });
            },
            .stackrel, .overset, .underset => {
                const over = try p.arg();
                const base = try p.arg();
                return try p.add(.{ .kind = .stack, .class = if (id == .stackrel) .rel else p.classIn(base), .a = base, .b = if (id == .underset) NONE else over, .c = if (id == .underset) over else NONE });
            },
            .not => {
                const x = try p.arg();
                const inner = p.nodes[x].a;
                if (inner != NONE and p.nodes[inner].kind == .symbol) {
                    const n = &p.nodes[inner];
                    const known: u21 = switch (n.cp) {
                        '=' => 0x2260,
                        0x2208 => 0x2209,
                        0x220B => 0x220C,
                        0x2203 => 0x2204,
                        0x2282 => 0x2284,
                        0x2283 => 0x2285,
                        0x2286 => 0x2288,
                        0x2287 => 0x2289,
                        0x2261 => 0x2262,
                        0x223C => 0x2241,
                        0x2248 => 0x2249,
                        0x2245 => 0x2247,
                        '<' => 0x226E,
                        '>' => 0x226F,
                        0x2264 => 0x2270,
                        0x2265 => 0x2271,
                        0x2223 => 0x2224,
                        0x2225 => 0x2226,
                        else => 0,
                    };
                    if (known != 0) {
                        n.cp = known;
                        return inner;
                    }
                }
                return try p.add(.{ .kind = .not, .class = p.classIn(x), .a = x });
            },
            .phantom, .hphantom, .vphantom => {
                const x = try p.arg();
                return try p.add(.{ .kind = .phantom, .a = x, .flag = if (id == .phantom) 0 else if (id == .hphantom) 1 else 2 });
            },
            .boxed, .fbox => {
                const x = try p.arg();
                return try p.add(.{ .kind = .frame, .a = x });
            },
            .textcolor => {
                const r = p.rawArg();
                const x = try p.arg();
                return try p.add(.{ .kind = .color, .a = x, .start = colorOf(p.s[r[0]..r[1]]) });
            },
            .color => {
                const r = p.rawArg();
                return try p.add(.{ .kind = .color, .class = .none, .start = colorOf(p.s[r[0]..r[1]]) });
            },
            .substack => {
                p.skip();
                if (p.i >= p.s.len or p.s[p.i] != '{') return try p.arg();
                p.i += 1;
                const m = try p.grid(.{ .small = true }, "");
                if (p.i < p.s.len and p.s[p.i] == '}') p.i += 1;
                return m;
            },
            .xrightarrow, .xleftarrow => {
                var under: u32 = NONE;
                p.skip();
                if (p.i < p.s.len and p.s[p.i] == '[') {
                    p.i += 1;
                    under = try p.row(']');
                    if (p.i < p.s.len and p.s[p.i] == ']') p.i += 1;
                }
                const over = try p.arg();
                return try p.add(.{ .kind = .arrow, .class = .rel, .cp = if (id == .xrightarrow) 0x2192 else 0x2190, .b = over, .c = under });
            },
            .pmod, .mod => {
                const x = try p.arg();
                const word = try p.add(.{ .kind = .name, .text = "mod" });
                const gap = try p.add(.{ .kind = .space, .class = .none, .num = 0.33 });
                p.nodes[word].next = gap;
                p.nodes[gap].next = x;
                const r = try p.add(.{ .kind = .row, .a = word });
                const lead = try p.add(.{ .kind = .space, .class = .none, .num = 0.44 });
                p.nodes[lead].next = if (id == .pmod) try p.add(.{ .kind = .fence, .cp = '(', .cp2 = ')', .a = r }) else r;
                return try p.add(.{ .kind = .row, .a = lead });
            },
            .tag => {
                const r = p.rawArg();
                const gap = try p.add(.{ .kind = .space, .class = .none, .num = 2 });
                const word = try p.add(.{ .kind = .text, .variant = .text, .start = r[0], .end = r[1] });
                p.nodes[gap].next = try p.add(.{ .kind = .fence, .cp = '(', .cp2 = ')', .a = word });
                return try p.add(.{ .kind = .row, .a = gap });
            },
            .label => {
                _ = p.rawArg();
                return null;
            },
            .hspace => {
                if (p.i < p.s.len and p.s[p.i] == '*') p.i += 1;
                const r = p.rawArg();
                return try p.add(.{ .kind = .space, .class = .none, .num = length(p.s[r[0]..r[1]]) });
            },
            .mathop, .mathbin, .mathrel, .mathord, .mathopen, .mathclose, .mathpunct, .mathinner => {
                const x = try p.arg();
                p.nodes[x].class = switch (id) {
                    .mathop => .op,
                    .mathbin => .bin,
                    .mathrel => .rel,
                    .mathopen => .open,
                    .mathclose => .close,
                    .mathpunct => .punct,
                    .mathinner => .inner,
                    else => .ord,
                };
                return x;
            },
            .nonumber, .notag, .hline, .limits, .nolimits, .relax, .mathstrut, .strut => return null,
        }
    }

    fn classIn(p: *Parser, at: u32) Class {
        const a = p.nodes[at].a;
        return if (p.nodes[at].kind == .row and a != NONE and p.nodes[a].next == NONE) p.nodes[a].class else .ord;
    }

    fn styled(p: *Parser, x: u32, s: Style) Error!u32 {
        const st = try p.add(.{ .kind = .style, .class = .none, .flag = @backingInt(s) });
        p.nodes[st].next = x;
        return p.add(.{ .kind = .row, .class = .inner, .a = st });
    }

    fn environment(p: *Parser, from: usize) Error!?u32 {
        const r = p.rawArg();
        const name = p.s[r[0]..r[1]];
        const env = environments.get(name) orelse {
            if (p.partial and p.i >= p.s.len) return null;
            return try p.add(.{ .kind = .unknown, .start = @intCast(from), .end = @intCast(p.i) });
        };
        var spec: []const u8 = "";
        if (env.cols == .spec) {
            const c = p.rawArg();
            spec = p.s[c[0]..c[1]];
        } else if (std.mem.startsWith(u8, name, "alignat") or std.mem.eql(u8, name, "alignedat")) _ = p.rawArg();
        const m = try p.grid(env, spec);
        p.nodes[m].start = @intFromBool(isDisplayEnv(name));
        if (p.nextIs("end")) {
            p.i = p.commandEnd();
            _ = p.rawArg();
        }
        return m;
    }

    /// Rows and cells up to the end of the environment. Each row is a row
    /// node (with extra space below in `num`) whose children are the cells.
    fn grid(p: *Parser, env: Env, spec: []const u8) Error!u32 {
        p.depth += 1;
        defer p.depth -= 1;
        if (p.depth > MAX_DEPTH) return error.TooDeep;
        const at = try p.add(.{ .kind = .matrix, .class = .inner, .cp = env.left, .cp2 = env.right, .flag = @backingInt(env.cols), .text = spec, .num = if (env.small) 1 else 0 });
        var last_row: u32 = NONE;
        while (true) {
            const line = try p.add(.{ .kind = .row });
            // Lines above this row.
            while (true) {
                p.skip();
                if (!p.nextIs("hline")) break;
                p.i = p.commandEnd();
                p.nodes[line].flag += if (p.nodes[line].flag < 2) 1 else 0;
            }
            if (last_row == NONE) p.nodes[at].a = line else p.nodes[last_row].next = line;
            last_row = line;
            var last: u32 = NONE;
            while (true) {
                const cell = try p.row(0);
                if (last == NONE) p.nodes[line].a = cell else p.nodes[last].next = cell;
                last = cell;
                if (p.i < p.s.len and p.s[p.i] == '&') p.i += 1 else break;
            }
            if (p.nextIs("\\") or p.nextIs("cr") or p.nextIs("tabularnewline")) {
                p.i = p.commandEnd();
                if (p.i < p.s.len and p.s[p.i] == '*') p.i += 1;
                if (p.i < p.s.len and p.s[p.i] == '[') if (p.optional()) |o| {
                    p.nodes[line].num = length(p.s[o[0]..o[1]]);
                };
            } else break;
        }
        return at;
    }
};

/// A TeX length in em.
fn length(s: []const u8) f32 {
    const t = std.mem.trim(u8, s, " ");
    var e: usize = 0;
    while (e < t.len and (std.ascii.isDigit(t[e]) or t[e] == '.' or t[e] == '-')) e += 1;
    const v = std.fmt.parseFloat(f32, t[0..e]) catch return 0;
    const unit = std.mem.trim(u8, t[e..], " ");
    const f: f32 = if (std.mem.eql(u8, unit, "em")) 1 else if (std.mem.eql(u8, unit, "ex")) 0.43 else if (std.mem.eql(u8, unit, "mu")) 1.0 / 18.0 else if (std.mem.eql(u8, unit, "cm")) 2.85 else if (std.mem.eql(u8, unit, "mm")) 0.285 else 0.1;
    return std.math.clamp(v * f, -20, 20);
}

// ── Setting ──────────────────────────────────────────────────────────────

/// Space between neighbours in 1/18 em; negative means only at full size.
fn gapBetween(l: Class, r: Class) i8 {
    const t = [8][8]i8{
        // ord op bin rel open close punct inner
        .{ 0, 3, -4, -5, 0, 0, 0, -3 },
        .{ 3, 3, 0, -5, 0, 0, 0, -3 },
        .{ -4, -4, 0, 0, -4, 0, 0, -4 },
        .{ -5, -5, 0, 0, -5, 0, 0, -5 },
        .{ 0, 0, 0, 0, 0, 0, 0, 0 },
        .{ 0, 3, -4, -5, 0, 0, 0, -3 },
        .{ -3, -3, 0, -3, -3, -3, -3, -3 },
        .{ -3, 3, -4, -5, -3, 0, -3, -3 },
    };
    return t[@backingInt(l)][@backingInt(r)];
}

const Layout = struct {
    src: []const u8,
    /// Layout notes piece ranges in `start` and `end` of rows it moves later.
    nodes: []Node,
    out: []Piece,
    n: usize = 0,
    cells: []Box,
    n_cells: usize = 0,
    font: Font,
    size: f32,
    color: u32 = 0,
    unknown: u32 = 0,

    fn em(l: *Layout, s: Style) f32 {
        return l.size * s.scale();
    }

    fn put(l: *Layout, p: Piece) Error!void {
        if (l.n == l.out.len) return error.PiecesFull;
        l.out[l.n] = p;
        l.out[l.n].color = l.color;
        l.out[l.n].thick = l.font.thick;
        l.n += 1;
    }

    fn shift(l: *Layout, from: usize, dx: f32, dy: f32) void {
        if (dx == 0 and dy == 0) return;
        for (l.out[from..l.n]) |*p| {
            p.x += dx;
            p.y += dy;
        }
    }

    fn glyph(l: *Layout, cp: u21, v: Variant, size: f32) Error!Box {
        const m = l.font.glyph(l.font.ctx, cp, v, size);
        try l.put(.{ .kind = .glyph, .cp = cp, .variant = v, .size = size, .w = m.advance });
        return .{ .w = m.advance, .ascent = m.ascent, .descent = m.descent };
    }

    fn words(l: *Layout, kind: PieceKind, s: []const u8, v: Variant, size: f32) Error!Box {
        const m = l.font.text(l.font.ctx, s, v, size);
        try l.put(.{ .kind = kind, .text = s, .variant = v, .size = size, .w = m.advance });
        return .{ .w = m.advance, .ascent = m.ascent, .descent = m.descent };
    }

    /// A delimiter at least `h` high, centred on the axis.
    fn fence(l: *Layout, cp: u21, h: f32, e: f32) Error!Box {
        if (cp == 0) return .{ .w = 0.12 * e };
        const from = l.n;
        const b = try l.glyph(cp, .roman, e);
        if (b.height() >= h * 0.95) return b;
        l.n = from;
        const w = @min(b.w * (1 + 0.12 * (h / e - 1)), b.w * 1.6);
        const top = -l.font.axis * e - h / 2;
        try l.put(.{ .kind = .stretch, .cp = cp, .x = 0, .y = top, .w = w, .h = h, .size = e });
        return .{ .w = w, .ascent = -top, .descent = top + h };
    }

    fn fenceHeight(l: *const Layout, b: Box, e: f32) f32 {
        const reach = @max(b.ascent - l.font.axis * e, b.descent + l.font.axis * e);
        return @max(2 * reach * 0.95, 2 * reach - 0.35 * e);
    }

    fn row(l: *Layout, first: u32, style: Style) Error!Box {
        var st = style;
        const keep = l.color;
        defer l.color = keep;
        var box: Box = .{};
        var prev: Class = .none;
        var at = first;
        while (at != NONE) : (at = l.nodes[at].next) {
            const n = l.nodes[at];
            switch (n.kind) {
                .style => {
                    st = @fromBackingInt(@intCast(n.flag));
                    continue;
                },
                .color => if (n.a == NONE) {
                    l.color = n.start;
                    continue;
                },
                .space => {
                    box.w += n.num * l.em(st);
                    continue;
                },
                else => {},
            }
            var class = n.class;
            if (class == .bin) {
                // A sign with nothing on one side is no operator.
                if (prev == .none or prev == .bin or prev == .op or prev == .rel or prev == .open or prev == .punct) class = .ord else {
                    var k = n.next;
                    while (k != NONE and l.nodes[k].class == .none) k = l.nodes[k].next;
                    if (k == NONE or l.nodes[k].class == .rel or l.nodes[k].class == .close or l.nodes[k].class == .punct) class = .ord;
                }
            }
            if (prev != .none and class != .none) {
                const g = gapBetween(prev, class);
                if (g > 0 or (g < 0 and @backingInt(st) <= 1)) box.w += @as(f32, @floatFromInt(@abs(g))) / 18.0 * l.em(st);
            }
            const from = l.n;
            const b = try l.lay(at, st);
            l.shift(from, box.w, 0);
            box.w += b.w;
            box.ascent = @max(box.ascent, b.ascent);
            box.descent = @max(box.descent, b.descent);
            prev = class;
        }
        box.w = @max(box.w, 0);
        return box;
    }

    fn lay(l: *Layout, at: u32, style: Style) Error!Box {
        const n = l.nodes[at];
        const e = l.em(style);
        switch (n.kind) {
            .row => return l.row(n.a, style),
            .symbol => {
                if (n.class == .op and n.cp > 0x2000) {
                    const integral = n.cp >= 0x222B and n.cp <= 0x2230;
                    const grow: f32 = if (style == .display) (if (integral) 1.9 else 1.45) else if (integral) 1.2 else 1.05;
                    const from = l.n;
                    const b = try l.glyph(n.cp, .roman, e * grow);
                    // Centred on the axis.
                    const up = l.font.axis * e + (b.descent - b.ascent) / 2;
                    l.shift(from, 0, -up);
                    return .{ .w = b.w, .ascent = b.ascent + up, .descent = b.descent - up };
                }
                return l.glyph(n.cp, n.variant, e);
            },
            .name => return l.words(.text, n.text, .roman, e),
            .text => {
                var box: Box = .{};
                var i: usize = n.start;
                while (i < n.end) {
                    const stop = @min(std.mem.findScalarPos(u8, l.src[0..n.end], i, '\\') orelse n.end, n.end);
                    if (stop > i) {
                        const from = l.n;
                        const b = try l.words(.text, l.src[i..stop], n.variant, e);
                        l.shift(from, box.w, 0);
                        box = .{ .w = box.w + b.w, .ascent = @max(box.ascent, b.ascent), .descent = @max(box.descent, b.descent) };
                    }
                    // The escaped character starts the next stretch.
                    i = stop + 1;
                    if (i < n.end and l.src[i] == '\\') {
                        const from = l.n;
                        const b = try l.words(.text, l.src[i .. i + 1], n.variant, e);
                        l.shift(from, box.w, 0);
                        box.w += b.w;
                        i += 1;
                    }
                }
                return box;
            },
            .unknown => {
                l.unknown += 1;
                return l.words(.unknown, l.src[n.start..n.end], .mono, e * 0.9);
            },
            .space, .style => return .{},
            .color => {
                const keep = l.color;
                defer l.color = keep;
                l.color = n.start;
                return if (n.a == NONE) .{} else l.lay(n.a, style);
            },
            .phantom => {
                const from = l.n;
                var b = try l.lay(n.a, style);
                l.n = from;
                if (n.flag == 1) b = .{ .w = b.w };
                if (n.flag == 2) b.w = 0;
                return b;
            },
            .frame => {
                const pad = 0.3 * e;
                const from = l.n;
                const b = try l.lay(n.a, style);
                l.shift(from, pad, 0);
                const box: Box = .{ .w = b.w + 2 * pad, .ascent = b.ascent + pad, .descent = b.descent + pad };
                try l.put(.{ .kind = .frame, .y = -box.ascent, .w = box.w, .h = box.height(), .size = e });
                return box;
            },
            .not => {
                const b = try l.lay(n.a, style);
                const from = l.n;
                const s = try l.glyph('/', .roman, e);
                l.shift(from, (b.w - s.w) / 2, 0);
                return b;
            },
            .frac => return l.fraction(n, style),
            .sqrt => return l.root(n, style),
            .scripts => return l.withScripts(n, style),
            .stack => {
                const from = l.n;
                const base = try l.lay(n.a, style);
                return l.limits(base, from, n.b, n.c, style);
            },
            .fence => {
                return l.fenced(n, style);
            },
            .sized => return l.fence(n.cp, n.num * e, e),
            .matrix => return l.matrix(n, style),
            .accent => {
                const b = try l.lay(n.a, style);
                const from = l.n;
                const s = try l.glyph(n.cp, .roman, e);
                // Marks sit where the font has them for a small letter; raise
                // them by what the base is higher.
                const vec = n.cp == 0x2192;
                const rise = if (vec) b.ascent + 0.02 * e else @max(0, b.ascent - 0.45 * e);
                if (vec) {
                    l.n = from;
                    const w = @max(b.w * 0.8, 0.4 * e);
                    try l.put(.{ .kind = .stretch, .cp = n.cp, .x = (b.w - w) / 2 + 0.05 * e, .y = -b.ascent - 0.27 * e, .w = w, .h = 0.16 * e, .size = e });
                    return .{ .w = b.w, .ascent = b.ascent + 0.29 * e, .descent = b.descent };
                }
                l.shift(from, (b.w - s.w) / 2 + 0.03 * e, -rise);
                return .{ .w = b.w, .ascent = @max(b.ascent, s.ascent + rise), .descent = b.descent };
            },
            .wide => {
                const b = try l.lay(n.a, style);
                const t = l.font.thick * e;
                switch (n.cp) {
                    0xAF => {
                        try l.put(.{ .kind = .rule, .y = -b.ascent - 3 * t - t, .w = b.w, .h = t });
                        return .{ .w = b.w, .ascent = b.ascent + 5 * t, .descent = b.descent };
                    },
                    '_' => {
                        try l.put(.{ .kind = .rule, .y = b.descent + 2 * t, .w = b.w, .h = t });
                        return .{ .w = b.w, .ascent = b.ascent, .descent = b.descent + 4 * t };
                    },
                    0x23DF => {
                        try l.put(.{ .kind = .stretch, .cp = n.cp, .y = b.descent + 0.08 * e, .w = b.w, .h = 0.28 * e, .size = e });
                        return .{ .w = b.w, .ascent = b.ascent, .descent = b.descent + 0.4 * e };
                    },
                    else => {
                        const h: f32 = if (n.cp == 0x23DE) 0.28 * e else 0.2 * e;
                        try l.put(.{ .kind = .stretch, .cp = n.cp, .y = -b.ascent - 0.08 * e - h, .w = b.w, .h = h, .size = e });
                        return .{ .w = b.w, .ascent = b.ascent + h + 0.12 * e, .descent = b.descent };
                    },
                }
            },
            .arrow => {
                const small = style.smaller();
                const from = l.n;
                var over: Box = .{};
                var under: Box = .{};
                if (n.b != NONE) over = try l.lay(n.b, small);
                const mid = l.n;
                if (n.c != NONE) under = try l.lay(n.c, small);
                const w = @max(@max(over.w, under.w) + 0.6 * e, 1.2 * e);
                const mid_y = -l.font.axis * e;
                const lift = mid_y - 0.16 * e - over.descent;
                const drop = mid_y + 0.16 * e + under.ascent;
                for (l.out[from..mid]) |*p| {
                    p.x += (w - over.w) / 2;
                    p.y += lift;
                }
                l.shift(mid, (w - under.w) / 2, drop);
                try l.put(.{ .kind = .stretch, .cp = n.cp, .y = mid_y - 0.11 * e, .w = w, .h = 0.22 * e, .size = e });
                return .{ .w = w, .ascent = if (n.b != NONE) over.ascent - lift else 0.4 * e, .descent = if (n.c != NONE) @max(0, drop + under.descent) else 0 };
            },
        }
    }

    fn fraction(l: *Layout, n: Node, style: Style) Error!Box {
        const e = l.em(style);
        const inner = style.inside();
        const big = style == .display;
        const t = l.font.thick * e;
        const start = l.n;
        const num = try l.lay(n.a, inner);
        const mid = l.n;
        const den = try l.lay(n.b, inner);
        const gap: f32 = if (big) 3 * t else 1.6 * t;
        const pad = 0.12 * e;
        const w = @max(num.w, den.w) + 2 * pad;
        const up = @max(l.font.axis * e + t / 2 + gap + num.descent, if (big) 0.677 * e else 0.42 * e);
        const down = @max(-l.font.axis * e + t / 2 + gap + den.ascent, if (big) 0.686 * e else 0.345 * e);
        for (l.out[start..mid]) |*p| {
            p.x += (w - num.w) / 2;
            p.y -= up;
        }
        l.shift(mid, (w - den.w) / 2, down);
        if (n.flag == 1) try l.put(.{ .kind = .rule, .x = pad / 2, .y = -l.font.axis * e - t / 2, .w = w - pad, .h = t });
        var box: Box = .{ .w = w, .ascent = up + num.ascent, .descent = down + den.descent };
        if (n.cp != 0) {
            const h = l.fenceHeight(box, e);
            var from = l.n;
            const left = try l.fence(n.cp, h, e);
            // The sign was added last but stands first.
            for (l.out[start..from]) |*p| p.x += left.w;
            from = l.n;
            const right = try l.fence(n.cp2, h, e);
            l.shift(from, left.w + box.w, 0);
            box = .{ .w = left.w + box.w + right.w, .ascent = @max(box.ascent, left.ascent), .descent = @max(box.descent, left.descent) };
        }
        return box;
    }

    fn root(l: *Layout, n: Node, style: Style) Error!Box {
        const e = l.em(style);
        const t = l.font.thick * e;
        const from = l.n;
        const b = try l.lay(n.a, style);
        const a = @max(b.ascent, 0.5 * e);
        const gap: f32 = if (style == .display) 0.17 * e else 0.1 * e;
        const top = a + gap + t;
        const d = b.descent + 0.06 * e;
        const sign = @min(0.55 * e + 0.05 * (top + d), 0.95 * e);
        l.shift(from, sign, 0);
        try l.put(.{ .kind = .stretch, .cp = 0x221A, .y = -top, .w = sign, .h = top + d, .size = e });
        try l.put(.{ .kind = .rule, .x = sign, .y = -top, .w = b.w + 0.06 * e, .h = t });
        var box: Box = .{ .w = sign + b.w + 0.08 * e, .ascent = top + t, .descent = d };
        if (n.b != NONE) {
            const all = l.n;
            const i = try l.lay(n.b, .tiny);
            const lift = 0.6 * (top + d) - d;
            const room = @max(0, i.w - 0.45 * sign);
            for (l.out[from..all]) |*p| p.x += room;
            l.shift(all, room + 0.45 * sign - i.w, -lift);
            box.w += room;
            box.ascent = @max(box.ascent, lift + i.ascent);
        }
        return box;
    }

    fn withScripts(l: *Layout, n: Node, style: Style) Error!Box {
        const start = l.n;
        const base = try l.lay(n.a, style);
        if (n.flag == 2 or (n.flag == 1 and style == .display)) return l.limits(base, start, n.b, n.c, style);
        const e = l.em(style);
        const small = style.smaller();
        const core = l.nodes[n.a];
        const integral = core.kind == .symbol and core.cp >= 0x222B and core.cp <= 0x2230;
        const letter = core.kind == .symbol and !integral;
        var up: f32 = if (style == .display) 0.413 * e else 0.363 * e;
        var down: f32 = 0.15 * e;
        if (!letter) {
            up = @max(up, base.ascent - 0.386 * e * 0.7);
            down = @max(down, base.descent + 0.05 * e);
        }
        var box = base;
        const gap: f32 = 0.05 * e;
        const from = l.n;
        var sup: Box = .{};
        var sub: Box = .{};
        if (n.b != NONE) sup = try l.lay(n.b, small);
        const mid = l.n;
        if (n.c != NONE) sub = try l.lay(n.c, small);
        if (n.b != NONE) up = @max(up, sup.descent + 0.11 * e);
        if (n.c != NONE) {
            down = @max(down, sub.ascent - 0.345 * e);
            if (n.b != NONE) {
                down = @max(down, 0.247 * e);
                // Keep the two apart.
                const space = (up - sup.descent) - (sub.ascent - down);
                if (space < 4 * l.font.thick * e) down += 4 * l.font.thick * e - space;
            }
        }
        for (l.out[from..mid]) |*p| {
            p.x += base.w + gap;
            p.y -= up;
        }
        // The lower limit of an integral tucks under its slant.
        const tuck: f32 = if (integral) 0.25 * base.w else 0;
        l.shift(mid, base.w + gap - tuck, down);
        if (n.b != NONE) box.ascent = @max(box.ascent, up + sup.ascent);
        if (n.c != NONE) box.descent = @max(box.descent, down + sub.descent);
        box.w = base.w + gap + @max(sup.w, sub.w - tuck);
        return box;
    }

    /// Scripts above and below a base whose pieces start at `from`.
    fn limits(l: *Layout, base: Box, from: usize, over: u32, under: u32, style: Style) Error!Box {
        const e = l.em(style);
        const small = style.smaller();
        var sup: Box = .{};
        var sub: Box = .{};
        const first = l.n;
        if (over != NONE) sup = try l.lay(over, small);
        const mid = l.n;
        if (under != NONE) sub = try l.lay(under, small);
        const w = @max(base.w, @max(sup.w, sub.w));
        const up = base.ascent + 0.15 * e + sup.descent;
        const down = base.descent + 0.15 * e + sub.ascent;
        for (l.out[from..first]) |*p| p.x += (w - base.w) / 2;
        for (l.out[first..mid]) |*p| {
            p.x += (w - sup.w) / 2;
            p.y -= up;
        }
        l.shift(mid, (w - sub.w) / 2, down);
        return .{
            .w = w,
            .ascent = if (over != NONE) up + sup.ascent else base.ascent,
            .descent = if (under != NONE) down + sub.descent else base.descent,
        };
    }

    const MAX_COLS = 64;

    fn matrix(l: *Layout, n: Node, style: Style) Error!Box {
        const small = n.num == 1;
        const cols: Cols = @fromBackingInt(@intCast(n.flag));
        const cell_style: Style = if (small) style.smaller() else if (n.start == 1) .display else if (style == .display) .text else style;
        const e = l.em(cell_style);
        const first = l.n;
        const cells_at = l.n_cells;
        defer l.n_cells = cells_at;
        var widths: [MAX_COLS]f32 = @splat(0);
        var n_cols: usize = 0;
        var r = n.a;
        while (r != NONE) : (r = l.nodes[r].next) {
            var c = l.nodes[r].a;
            var k: usize = 0;
            while (c != NONE) : (c = l.nodes[c].next) {
                const from = l.n;
                const b = try l.row(l.nodes[c].a, cell_style);
                l.nodes[c].start = @intCast(from);
                l.nodes[c].end = @intCast(l.n);
                if (l.n_cells == l.cells.len or k == MAX_COLS) return error.CellsFull;
                l.cells[l.n_cells] = b;
                l.n_cells += 1;
                widths[k] = @max(widths[k], b.w);
                k += 1;
            }
            n_cols = @max(n_cols, k);
        }
        // Column positions, alignment and upright lines.
        var how: [MAX_COLS]u8 = @splat('c');
        var bar: [MAX_COLS + 1]bool = @splat(false);
        switch (cols) {
            .center => {},
            .left => how = @splat('l'),
            .right_left => for (&how, 0..) |*h, i| {
                h.* = if (i % 2 == 0) 'r' else 'l';
            },
            .spec => {
                var k: usize = 0;
                for (n.text) |ch| switch (ch) {
                    'l', 'c', 'r' => if (k < MAX_COLS) {
                        how[k] = ch;
                        k += 1;
                    },
                    '|' => bar[k] = true,
                    else => {},
                };
            },
        }
        const between: f32 = if (small) 0.4 * e else e;
        var x_of: [MAX_COLS + 1]f32 = undefined;
        var x: f32 = if (cols == .spec) between / 2 else 0;
        for (0..n_cols) |k| {
            x_of[k] = x;
            x += widths[k];
            if (k + 1 < n_cols) x += if (cols != .right_left) between else if (k % 2 == 0) 0.28 * e else 2 * e;
        }
        if (cols == .spec) x += between / 2;
        const total = x;
        // Rows, first with their baselines counted from the top.
        const strut_up: f32 = if (small) 0.7 * e else 0.84 * e;
        const strut_down: f32 = if (small) 0.25 * e else 0.36 * e;
        const loose: f32 = if (n.start == 1) 0.3 * e else 0;
        const t = l.font.thick * e;
        var y: f32 = 0;
        var at = cells_at;
        r = n.a;
        while (r != NONE) : (r = l.nodes[r].next) {
            const line = l.nodes[r];
            const alone = line.a != NONE and l.nodes[line.a].next == NONE;
            // The empty row after a final \\ only carries its line.
            const empty = line.next == NONE and alone and l.nodes[line.a].a == NONE and r != n.a;
            for (0..line.flag) |_| {
                try l.put(.{ .kind = .rule, .y = y, .w = total, .h = t });
                y += 3 * t;
            }
            if (empty) break;
            var up = strut_up;
            var down = strut_down;
            var c = line.a;
            var k: usize = at;
            while (c != NONE) : (c = l.nodes[c].next) {
                up = @max(up, l.cells[k].ascent + 0.08 * e);
                down = @max(down, l.cells[k].descent + 0.08 * e);
                k += 1;
            }
            y += up;
            c = line.a;
            var col: usize = 0;
            while (c != NONE) : (c = l.nodes[c].next) {
                const slack = widths[col] - l.cells[at].w;
                const dx = x_of[col] + switch (how[col]) {
                    'l' => 0,
                    'r' => slack,
                    else => slack / 2,
                };
                for (l.out[l.nodes[c].start..l.nodes[c].end]) |*p| {
                    p.x += dx;
                    p.y += y;
                }
                at += 1;
                col += 1;
            }
            y += down + line.num * e + if (line.next != NONE) loose else 0;
        }
        const height = @max(y, 0.1 * e);
        for (0..n_cols + 1) |k| if (bar[k]) {
            const bx = if (k == 0) 0 else if (k == n_cols) total - t else x_of[k] - between / 2;
            try l.put(.{ .kind = .rule, .x = bx, .y = 0, .w = t, .h = height });
        };
        // Centre the whole on the axis of the text around it.
        const top = -l.font.axis * l.em(style) - height / 2;
        l.shift(first, 0, top);
        var box: Box = .{ .w = total, .ascent = -top, .descent = top + height };
        if (n.cp != 0 or n.cp2 != 0) {
            const o = l.em(style);
            const h = height * 0.98;
            var from = l.n;
            var left: Box = .{};
            if (n.cp != 0) left = try l.fence(n.cp, h, o);
            left.w += 0.1 * o;
            for (l.out[first..from]) |*p| p.x += left.w;
            from = l.n;
            var right: Box = .{};
            if (n.cp2 != 0) right = try l.fence(n.cp2, h, o);
            l.shift(from, left.w + total + 0.1 * o, 0);
            box.w = left.w + total + 0.1 * o + right.w;
            box.ascent = @max(box.ascent, @max(left.ascent, right.ascent));
            box.descent = @max(box.descent, @max(left.descent, right.descent));
        }
        return box;
    }

    /// \left ... \middle ... \right. The content is set once; the signs are
    /// added when its height is known.
    fn fenced(l: *Layout, n: Node, style: Style) Error!Box {
        const e = l.em(style);
        const first = l.n;
        var inner: Box = .{};
        var k = n.a;
        while (k != NONE) : (k = l.nodes[k].next) {
            if (l.nodes[k].kind == .sized) {
                l.nodes[k].start = @intCast(l.n);
                l.nodes[k].num = inner.w;
                continue;
            }
            const from = l.n;
            const b = try l.lay(k, style);
            l.shift(from, inner.w, 0);
            inner = .{ .w = inner.w + b.w, .ascent = @max(inner.ascent, b.ascent), .descent = @max(inner.descent, b.descent) };
        }
        const h = l.fenceHeight(inner, e);
        const stop = l.n;
        var moved: f32 = 0;
        k = n.a;
        while (k != NONE) : (k = l.nodes[k].next) if (l.nodes[k].kind == .sized) {
            const from = l.n;
            const gap = 0.2 * e;
            const b = try l.fence(l.nodes[k].cp, h, e);
            l.shift(from, l.nodes[k].num + moved + gap, 0);
            for (l.out[l.nodes[k].start..stop]) |*p| p.x += b.w + 2 * gap;
            moved += b.w + 2 * gap;
        };
        var from = l.n;
        const left = try l.fence(n.cp, h, e);
        for (l.out[first..from]) |*p| p.x += left.w;
        from = l.n;
        const right = try l.fence(n.cp2, h, e);
        l.shift(from, left.w + inner.w + moved, 0);
        return .{
            .w = left.w + inner.w + moved + right.w,
            .ascent = @max(inner.ascent, @max(left.ascent, right.ascent)),
            .descent = @max(inner.descent, @max(left.descent, right.descent)),
        };
    }
};

/// The Unicode mathematical letter for a plain one, for fonts that have the
/// block. Characters without one come back unchanged.
pub fn alphabet(cp: u21, v: Variant) u21 {
    const upper = cp >= 'A' and cp <= 'Z';
    const lower = cp >= 'a' and cp <= 'z';
    if (cp >= '0' and cp <= '9') {
        const base: u21 = switch (v) {
            .bold, .bold_italic => 0x1D7CE,
            .double => 0x1D7D8,
            .sans => 0x1D7E2,
            .mono => 0x1D7F6,
            else => return cp,
        };
        return base + cp - '0';
    }
    if (cp >= 0x3B1 and cp <= 0x3C9) return switch (v) {
        .italic => 0x1D6FC + cp - 0x3B1,
        .bold => 0x1D6C2 + cp - 0x3B1,
        .bold_italic => 0x1D736 + cp - 0x3B1,
        else => cp,
    };
    if (!upper and !lower) return cp;
    const k: u21 = if (upper) cp - 'A' else cp - 'a' + 26;
    // Letters that existed before the block keep their old places.
    const old: u21 = switch (v) {
        .italic => if (cp == 'h') 0x210E else 0,
        .double => switch (cp) {
            'C' => 0x2102,
            'H' => 0x210D,
            'N' => 0x2115,
            'P' => 0x2119,
            'Q' => 0x211A,
            'R' => 0x211D,
            'Z' => 0x2124,
            else => 0,
        },
        .script => switch (cp) {
            'B' => 0x212C,
            'E' => 0x2130,
            'F' => 0x2131,
            'H' => 0x210B,
            'I' => 0x2110,
            'L' => 0x2112,
            'M' => 0x2133,
            'R' => 0x211B,
            'e' => 0x212F,
            'g' => 0x210A,
            'o' => 0x2134,
            else => 0,
        },
        .fraktur => switch (cp) {
            'C' => 0x212D,
            'H' => 0x210C,
            'I' => 0x2111,
            'R' => 0x211C,
            'Z' => 0x2128,
            else => 0,
        },
        else => 0,
    };
    if (old != 0) return old;
    const base: u21 = switch (v) {
        .bold => 0x1D400,
        .italic => 0x1D434,
        .bold_italic => 0x1D468,
        .script => 0x1D49C,
        .fraktur => 0x1D504,
        .double => 0x1D538,
        .sans => 0x1D5A0,
        .mono => 0x1D670,
        .roman, .text => return cp,
    };
    return base + k;
}

// ── Drawing stretched signs ──────────────────────────────────────────────

pub const Point = struct { x: f32, y: f32 };
pub const Strokes = struct {
    points: [72]Point = undefined,
    /// Each line is `points[ends[i-1]..ends[i]]`.
    ends: [6]u8 = @splat(0),
    n: u8 = 0,
    count: u8 = 0,
    width: f32 = 1,

    fn to(s: *Strokes, x: f32, y: f32) void {
        if (s.count == s.points.len) return;
        s.points[s.count] = .{ .x = x, .y = y };
        s.count += 1;
    }
    fn end(s: *Strokes) void {
        s.ends[s.n] = s.count;
        s.n += 1;
    }
    fn curve(s: *Strokes, a: Point, b: Point, c: Point, d: Point, steps: u8) void {
        for (0..steps + 1) |i| {
            const u = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(steps));
            const v = 1 - u;
            const k = [4]f32{ v * v * v, 3 * v * v * u, 3 * v * u * u, u * u * u };
            s.to(k[0] * a.x + k[1] * b.x + k[2] * c.x + k[3] * d.x, k[0] * a.y + k[1] * b.y + k[2] * c.y + k[3] * d.y);
        }
    }
    pub fn line(s: *const Strokes, i: usize) []const Point {
        return s.points[if (i == 0) 0 else s.ends[i - 1]..s.ends[i]];
    }
};

/// Lines that draw a `stretch` or `frame` piece.
pub fn strokes(p: Piece) Strokes {
    var s: Strokes = .{ .width = p.thick * 1.15 * p.size };
    const pad = s.width / 2;
    const l = p.x + p.w * 0.18 + pad;
    const r = p.x + p.w * 0.82 - pad;
    const t = p.y + pad;
    const b = p.y + p.h - pad;
    const mx = p.x + p.w / 2;
    const my = p.y + p.h / 2;
    if (p.kind == .frame) {
        s.to(p.x, p.y);
        s.to(p.x + p.w, p.y);
        s.to(p.x + p.w, p.y + p.h);
        s.to(p.x, p.y + p.h);
        s.to(p.x, p.y);
        s.end();
        return s;
    }
    const L = p.x + pad;
    const R = p.x + p.w - pad;
    switch (p.cp) {
        '(' => s.curve(.{ .x = r, .y = t }, .{ .x = l - (r - l) * 0.3, .y = t + p.h * 0.28 }, .{ .x = l - (r - l) * 0.3, .y = b - p.h * 0.28 }, .{ .x = r, .y = b }, 24),
        ')' => s.curve(.{ .x = l, .y = t }, .{ .x = r + (r - l) * 0.3, .y = t + p.h * 0.28 }, .{ .x = r + (r - l) * 0.3, .y = b - p.h * 0.28 }, .{ .x = l, .y = b }, 24),
        '[', 0x230A, 0x2308 => {
            if (p.cp != 0x230A) s.to(r, t);
            s.to(l, t);
            s.to(l, b);
            if (p.cp != 0x2308) s.to(r, b);
        },
        ']', 0x230B, 0x2309 => {
            if (p.cp != 0x230B) s.to(l, t);
            s.to(r, t);
            s.to(r, b);
            if (p.cp != 0x2309) s.to(l, b);
        },
        '{', '}' => {
            const near = if (p.cp == '{') r else l;
            const far = if (p.cp == '{') l else r;
            const k = @min(p.h * 0.25, p.size * 0.35);
            s.curve(.{ .x = near, .y = t }, .{ .x = mx, .y = t }, .{ .x = mx, .y = t + k * 0.4 }, .{ .x = mx, .y = t + k }, 8);
            s.curve(.{ .x = mx, .y = my - k }, .{ .x = mx, .y = my - k * 0.3 }, .{ .x = mx, .y = my }, .{ .x = far, .y = my }, 8);
            s.curve(.{ .x = far, .y = my }, .{ .x = mx, .y = my }, .{ .x = mx, .y = my + k * 0.3 }, .{ .x = mx, .y = my + k }, 8);
            s.curve(.{ .x = mx, .y = b - k }, .{ .x = mx, .y = b - k * 0.4 }, .{ .x = mx, .y = b }, .{ .x = near, .y = b }, 8);
        },
        0x2016, 0x2225 => {
            s.to(mx - p.w * 0.17, t);
            s.to(mx - p.w * 0.17, b);
            s.end();
            s.to(mx + p.w * 0.17, t);
            s.to(mx + p.w * 0.17, b);
        },
        0x27E8 => {
            s.to(r, t);
            s.to(l, my);
            s.to(r, b);
        },
        0x27E9 => {
            s.to(l, t);
            s.to(r, my);
            s.to(l, b);
        },
        '/' => {
            s.to(R, t);
            s.to(L, b);
        },
        '\\' => {
            s.to(L, t);
            s.to(R, b);
        },
        0x221A => {
            const h = @min(p.h * 0.55, p.size * 0.6);
            s.to(p.x + p.w * 0.04, b - h * 0.78);
            s.to(p.x + p.w * 0.26, b - h);
            s.to(p.x + p.w * 0.55, b);
            s.to(p.x + p.w, p.y + pad * 0.8);
        },
        0x2C6 => {
            s.to(L, b);
            s.to(mx, t);
            s.to(R, b);
        },
        0x2DC => s.curve(.{ .x = L, .y = b }, .{ .x = p.x + p.w * 0.35, .y = t - p.h * 0.8 }, .{ .x = p.x + p.w * 0.65, .y = b + p.h * 0.8 }, .{ .x = R, .y = t }, 20),
        0x23DE, 0x23DF => {
            const tip = if (p.cp == 0x23DE) t else b;
            const foot = if (p.cp == 0x23DE) b else t;
            const k = @min(p.w * 0.25, p.h);
            s.curve(.{ .x = L, .y = foot }, .{ .x = L, .y = my }, .{ .x = L + k * 0.3, .y = my }, .{ .x = L + k, .y = my }, 7);
            s.curve(.{ .x = mx - k, .y = my }, .{ .x = mx - k * 0.3, .y = my }, .{ .x = mx, .y = my }, .{ .x = mx, .y = tip }, 7);
            s.curve(.{ .x = mx, .y = tip }, .{ .x = mx, .y = my }, .{ .x = mx + k * 0.3, .y = my }, .{ .x = mx + k, .y = my }, 7);
            s.curve(.{ .x = R - k, .y = my }, .{ .x = R - k * 0.3, .y = my }, .{ .x = R, .y = my }, .{ .x = R, .y = foot }, 7);
        },
        0x2190, 0x2192, 0x2194 => {
            s.to(L, my);
            s.to(R, my);
            s.end();
            const k = @min(p.h, p.w * 0.4);
            if (p.cp != 0x2192) {
                s.to(L + k, t);
                s.to(L, my);
                s.to(L + k, b);
                if (p.cp == 0x2194) s.end();
            }
            if (p.cp != 0x2190) {
                s.to(R - k, t);
                s.to(R, my);
                s.to(R - k, b);
            }
        },
        // `|` and every sign without a shape of its own.
        else => {
            s.to(mx, t);
            s.to(mx, b);
        },
    }
    s.end();
    return s;
}

test {
    _ = @import("math_test.sig");
}
