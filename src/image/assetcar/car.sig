//! car — the Assets.car catalog: header, key format, facets, appearances,
//! renditions, and name lookup with UIKit/AppKit-style trait matching.
//!
//! Named BOM blocks and trees:
//!   CARHEADER          "RATC", u32 CoreUI version, u32 storage version,
//!                      u32 timestamp, u32 rendition count, char[128] main
//!                      version, char[256] version string, u8[16] UUID,
//!                      u32 checksum, u32 schema, u32 colour space,
//!                      u32 key semantics (little-endian)
//!   EXTENDED_METADATA  "META", four char[256]: thinning arguments,
//!                      deployment platform version, deployment platform,
//!                      authoring tool
//!   KEYFORMAT          "tmfk", u32 version, u32 count, u32 attribute[count]
//!   FACETKEYS (tree)   key: asset name; value: u16 hot x, u16 hot y,
//!                      u16 n, n x (u16 attribute, u16 value)
//!   APPEARANCEKEYS     key: appearance name; value: u16 id
//!   BITMAPKEYS         key: an integer (not a block); value: CoreUI's
//!                      per-name bitmap of present traits (kept raw)
//!   RENDITIONS (tree)  key: u16 value per KEYFORMAT attribute; value: CSI
//!
//! A facet's identifier attribute (17) ties a name to its renditions.
//! Rendition keys sort as bytes, so exact keys (internal links) resolve by
//! binary search; trait lookups scan the renditions of one identifier, or
//! binary-search a caller-built `Index` sorted by identifier.
//!
//! Layer 0: pure computation, no allocator.

const bom = @import("bom.sig");
const rendition = @import("rendition.sig");

const le16 = rendition.le16;
const le32 = rendition.le32;

pub const Error = bom.Error || rendition.Error || error{ NotCar, BadKeyFormat, BadFacet };

/// Rendition key attribute ids (CoreUI's kCRTheme...Name). 26 and 27 hold
/// glyph weight (1-9) and glyph size (1-3) in current catalogs.
pub const Attr = struct {
    pub const look: u16 = 0;
    pub const element: u16 = 1;
    pub const part: u16 = 2;
    pub const size: u16 = 3;
    pub const direction: u16 = 4;
    pub const placeholder: u16 = 5;
    pub const value: u16 = 6;
    pub const appearance: u16 = 7;
    pub const dimension1: u16 = 8;
    pub const dimension2: u16 = 9;
    pub const state: u16 = 10;
    pub const layer: u16 = 11;
    pub const scale: u16 = 12;
    pub const localization: u16 = 13;
    pub const presentation_state: u16 = 14;
    pub const idiom: u16 = 15;
    pub const subtype: u16 = 16;
    pub const identifier: u16 = 17;
    pub const previous_value: u16 = 18;
    pub const previous_state: u16 = 19;
    pub const h_size_class: u16 = 20;
    pub const v_size_class: u16 = 21;
    pub const memory_class: u16 = 22;
    pub const graphics_class: u16 = 23;
    pub const display_gamut: u16 = 24;
    pub const deployment_target: u16 = 25;
    pub const glyph_weight: u16 = 26;
    pub const glyph_size: u16 = 27;
};

pub const Idiom = struct {
    pub const universal: u16 = 0;
    pub const phone: u16 = 1;
    pub const pad: u16 = 2;
    pub const tv: u16 = 3;
    pub const car: u16 = 4;
    pub const watch: u16 = 5;
    pub const marketing: u16 = 6;
    pub const mac: u16 = 7;
    pub const vision: u16 = 8;
};

pub const SizeClass = struct {
    pub const any: u16 = 0;
    pub const compact: u16 = 1;
    pub const regular: u16 = 2;
};

pub const Appearance = enum { any, light, dark, high_contrast_light, high_contrast_dark };

pub const Direction = enum(u16) {
    /// Value in rendition keys (the "~rtl" files carry 4).
    right_to_left = 4,
    left_to_right = 5,
};

/// What the caller is drawing for. Defaults: Mac Catalyst at 2x, light,
/// left-to-right.
pub const Traits = struct {
    /// 1, 2 or 3.
    scale: u16 = 2,
    /// Idioms in preference order; universal (0) is always the last resort.
    idioms: []const u16 = &.{ Idiom.mac, Idiom.pad },
    appearance: Appearance = .light,
    direction: Direction = .left_to_right,
    /// 0 any, 1 compact, 2 regular.
    h_size_class: u16 = 0,
    v_size_class: u16 = 0,
    subtype: u16 = 0,
    localization: u16 = 0,
    /// 0 sRGB, 1 Display P3.
    display_gamut: u16 = 0,
    /// Device classes: renditions at or below are eligible, highest wins.
    memory_class: u16 = 0xffff,
    graphics_class: u16 = 0xffff,
    /// OS deployment level: renditions at or below are eligible.
    deployment_target: u16 = 0xffff,
    /// Symbol glyphs: 1-9 (4 regular) and 1-3 (2 medium).
    glyph_weight: u16 = 4,
    glyph_size: u16 = 2,
    /// Rank a scale-independent (vector/PDF/SVG) rendition above a bitmap
    /// of the wrong scale. A bitmap of the exact scale still wins.
    prefer_vector: bool = false,
};

pub const Header = struct {
    coreui_version: u32,
    storage_version: u32,
    rendition_count: u32,
    main_version: []const u8,
    version_string: []const u8,
    uuid: [16]u8,
    schema_version: u32,
    color_space: u32,
    key_semantics: u32,
};

pub const Metadata = struct {
    thinning_arguments: []const u8,
    deployment_platform_version: []const u8,
    deployment_platform: []const u8,
    authoring_tool: []const u8,
};

fn cstr(b: []const u8) []const u8 {
    var n: usize = 0;
    while (n < b.len and b[n] != 0) n += 1;
    return b[0..n];
}

pub const Facet = struct {
    name: []const u8,
    hot_x: u16,
    hot_y: u16,
    tokens: []const u8,

    pub fn parse(name: []const u8, v: []const u8) Error!Facet {
        if (v.len < 6) return error.BadFacet;
        const n = le16(v, 4);
        if (6 + @as(usize, n) * 4 > v.len) return error.BadFacet;
        return .{ .name = name, .hot_x = le16(v, 0), .hot_y = le16(v, 2), .tokens = v[6..][0 .. @as(usize, n) * 4] };
    }

    pub fn value(self: Facet, attr: u16) ?u16 {
        var p: usize = 0;
        while (p + 4 <= self.tokens.len) : (p += 4) {
            if (le16(self.tokens, p) == attr) return le16(self.tokens, p + 2);
        }
        return null;
    }

    pub fn identifier(self: Facet) u16 {
        return self.value(Attr.identifier) orelse 0;
    }
};

pub const Rendition = struct {
    key: []const u8,
    csi: rendition.Csi,
};

pub const max_key_attrs = 32;
const max_attr_id = 64;
const absent: u8 = 0xff;

pub const Catalog = struct {
    store: bom.Store,
    renditions_tree: bom.Tree,
    facets_tree: bom.Tree,
    appearances_tree: ?bom.Tree,
    bitmap_keys_tree: ?bom.Tree,
    header: Header,
    key_attrs: [max_key_attrs]u16,
    key_len: u8,
    attr_pos: [max_attr_id]u8,

    pub fn open(data: []const u8) Error!Catalog {
        const store = try bom.Store.open(data);
        const hdr = store.variableBlock("CARHEADER") catch return error.NotCar;
        if (hdr.len < 436 or !rendition.eql4(hdr, "RATC")) return error.NotCar;
        var c: Catalog = .{
            .store = store,
            .renditions_tree = try store.tree("RENDITIONS"),
            .facets_tree = try store.tree("FACETKEYS"),
            .appearances_tree = store.tree("APPEARANCEKEYS") catch null,
            .bitmap_keys_tree = store.tree("BITMAPKEYS") catch null,
            .header = .{
                .coreui_version = le32(hdr, 4),
                .storage_version = le32(hdr, 8),
                .rendition_count = le32(hdr, 16),
                .main_version = cstr(hdr[20..148]),
                .version_string = cstr(hdr[148..404]),
                .uuid = hdr[404..420].*,
                .schema_version = le32(hdr, 424),
                .color_space = le32(hdr, 428),
                .key_semantics = le32(hdr, 432),
            },
            .key_attrs = undefined,
            .key_len = 0,
            .attr_pos = [_]u8{absent} ** max_attr_id,
        };
        const kf = store.variableBlock("KEYFORMAT") catch return error.BadKeyFormat;
        if (kf.len < 12 or !rendition.eql4(kf, "tmfk")) return error.BadKeyFormat;
        const n = le32(kf, 8);
        if (n > max_key_attrs or 12 + 4 * @as(usize, n) > kf.len) return error.BadKeyFormat;
        for (0..n) |i| {
            const a = le32(kf, 12 + 4 * i);
            if (a >= max_attr_id) return error.BadKeyFormat;
            c.key_attrs[i] = @intCast(a);
            c.attr_pos[a] = @intCast(i);
        }
        c.key_len = @intCast(n);
        return c;
    }

    pub fn metadata(self: *const Catalog) ?Metadata {
        const m = self.store.variableBlock("EXTENDED_METADATA") catch return null;
        if (m.len < 1028 or !rendition.eql4(m, "META")) return null;
        return .{
            .thinning_arguments = cstr(m[4..260]),
            .deployment_platform_version = cstr(m[260..516]),
            .deployment_platform = cstr(m[516..772]),
            .authoring_tool = cstr(m[772..1028]),
        };
    }

    /// The value of `attr` in a rendition key (0 if the format lacks it).
    pub fn keyValue(self: *const Catalog, key: []const u8, attr: u16) u16 {
        if (attr >= max_attr_id) return 0;
        const pos = self.attr_pos[attr];
        if (pos == absent or @as(usize, pos) * 2 + 2 > key.len) return 0;
        return le16(key, @as(usize, pos) * 2);
    }

    pub fn facet(self: *const Catalog, name: []const u8) Error!?Facet {
        const e = (try self.facets_tree.find(name)) orelse return null;
        return try Facet.parse(name, try self.facets_tree.value(e));
    }

    pub fn facets(self: *const Catalog) Error!FacetIterator {
        return .{ .tree = &self.facets_tree, .it = try self.facets_tree.iterator() };
    }

    /// The id of a named appearance ("UIAppearanceDark").
    pub fn appearanceId(self: *const Catalog, name: []const u8) Error!?u16 {
        const t = self.appearances_tree orelse return null;
        const e = (try t.find(name)) orelse return null;
        const v = try t.value(e);
        if (v.len < 2) return null;
        return le16(v, 0);
    }

    pub fn renditions(self: *const Catalog) Error!RenditionIterator {
        return .{ .tree = &self.renditions_tree, .it = try self.renditions_tree.iterator() };
    }

    fn entryRendition(self: *const Catalog, e: bom.Entry) Error!Rendition {
        return .{
            .key = try self.renditions_tree.key(e),
            .csi = try rendition.Csi.parse(try self.renditions_tree.value(e)),
        };
    }

    /// Resolves an exact rendition key (binary search).
    pub fn renditionByKey(self: *const Catalog, key: []const u8) Error!?Rendition {
        const e = (try self.renditions_tree.find(key)) orelse return null;
        return try self.entryRendition(e);
    }

    /// The packed atlas an internal-link rendition points into.
    pub fn linkTarget(self: *const Catalog, link: rendition.InternalLink) Error!?Rendition {
        var key: [max_key_attrs * 2]u8 = undefined;
        for (0..self.key_len) |i| rendition.putLe16(&key, i * 2, link.keyValue(self.key_attrs[i]));
        return self.renditionByKey(key[0 .. @as(usize, self.key_len) * 2]);
    }

    /// Best rendition for `name` under `traits`, or null. See `rank` for
    /// the rules.
    pub fn lookup(self: *const Catalog, name: []const u8, traits: Traits) Error!?Rendition {
        return self.lookupIn(null, name, traits);
    }

    /// As `lookup`, but scans only the facet's identifier range of `index`.
    pub fn lookupIndexed(self: *const Catalog, index: *const Index, name: []const u8, traits: Traits) Error!?Rendition {
        return self.lookupIn(index, name, traits);
    }

    fn lookupIn(self: *const Catalog, index: ?*const Index, name: []const u8, traits: Traits) Error!?Rendition {
        const f = (try self.facet(name)) orelse return null;
        const ctx = try Ranker.init(self, f, traits);
        var best: ?bom.Entry = null;
        var best_rank: Rank = undefined;
        const id = f.identifier();
        if (index) |ix| {
            var i = ix.lowerBound(id);
            while (i < ix.entries.len and ix.entries[i].identifier == id) : (i += 1) {
                const e = ix.entries[i].entry;
                const key = try self.renditions_tree.key(e);
                if (ctx.rank(key)) |r| {
                    if (best == null or r.lessThan(best_rank)) {
                        best = e;
                        best_rank = r;
                    }
                }
            }
        } else {
            var it = try self.renditions_tree.iterator();
            while (try it.next()) |e| {
                const key = try self.renditions_tree.key(e);
                if (self.keyValue(key, Attr.identifier) != id) continue;
                if (ctx.rank(key)) |r| {
                    if (best == null or r.lessThan(best_rank)) {
                        best = e;
                        best_rank = r;
                    }
                }
            }
        }
        return if (best) |e| try self.entryRendition(e) else null;
    }

    /// Fills `storage` (one slot per rendition: `renditions_tree.count`)
    /// with (identifier, entry) pairs sorted by identifier, for
    /// `lookupIndexed`. Heap sort, in place.
    pub fn buildIndex(self: *const Catalog, storage: []IndexEntry) Error!Index {
        var n: usize = 0;
        var it = try self.renditions_tree.iterator();
        while (try it.next()) |e| {
            if (n == storage.len) return error.BadTree;
            const key = try self.renditions_tree.key(e);
            storage[n] = .{ .identifier = self.keyValue(key, Attr.identifier), .entry = e };
            n += 1;
        }
        heapSort(storage[0..n]);
        return .{ .entries = storage[0..n] };
    }
};

pub const IndexEntry = struct {
    identifier: u16,
    entry: bom.Entry,
};

pub const Index = struct {
    entries: []const IndexEntry,

    fn lowerBound(self: *const Index, id: u16) usize {
        var lo: usize = 0;
        var hi: usize = self.entries.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (self.entries[mid].identifier < id) lo = mid + 1 else hi = mid;
        }
        return lo;
    }
};

fn heapSort(a: []IndexEntry) void {
    if (a.len < 2) return;
    var start = a.len / 2;
    while (start > 0) {
        start -= 1;
        siftDown(a, start, a.len);
    }
    var end = a.len;
    while (end > 1) {
        end -= 1;
        const t = a[0];
        a[0] = a[end];
        a[end] = t;
        siftDown(a, 0, end);
    }
}

fn siftDown(a: []IndexEntry, start: usize, end: usize) void {
    var root = start;
    while (2 * root + 1 < end) {
        var child = 2 * root + 1;
        if (child + 1 < end and a[child].identifier < a[child + 1].identifier) child += 1;
        if (a[root].identifier >= a[child].identifier) return;
        const t = a[root];
        a[root] = a[child];
        a[child] = t;
        root = child;
    }
}

pub const FacetIterator = struct {
    tree: *const bom.Tree,
    it: bom.Iterator,

    pub fn next(self: *FacetIterator) Error!?Facet {
        const e = (try self.it.next()) orelse return null;
        return try Facet.parse(try self.tree.key(e), try self.tree.value(e));
    }
};

pub const RenditionIterator = struct {
    tree: *const bom.Tree,
    it: bom.Iterator,

    pub fn next(self: *RenditionIterator) Error!?Rendition {
        const e = (try self.it.next()) orelse return null;
        return .{ .key = try self.tree.key(e), .csi = try rendition.Csi.parse(try self.tree.value(e)) };
    }
};

// ── Matching ───────────────────────────────────────────────────────────────
//
// A rendition is eligible for a name when its identifier and every other
// attribute the facet names match, and each trait below accepts it. Among
// eligible renditions the lowest rank wins, compared field by field in this
// order (earlier fields dominate):
//
//   appearance   position in the fallback chain: light -> any; dark -> any;
//                high-contrast light -> HC light, light, HC any, any;
//                high-contrast dark -> HC dark, dark, HC any, any. Ids come
//                from APPEARANCEKEYS (UIAppearance* or NSAppearanceName*
//                names); id 0 is "any". Other appearances are ineligible.
//   idiom        position in traits.idioms, universal last; others no.
//   subtype      exact, then 0.
//   size classes exact, then any (0); a requested "any" still accepts a
//                specific class as a last resort.
//   direction    exact, then unspecified (0); the opposite direction is
//                ineligible (callers mirror flippable images themselves).
//   localization exact, then 0.
//   scale        exact; then the next larger; then smaller (nearest first);
//                scale-independent (0) last, or right after exact with
//                prefer_vector.
//   gamut        exact, then sRGB (0), then P3 on an sRGB device.
//   memory, graphics class, deployment target: values above the traits'
//                are ineligible; the highest at or below wins.
//   glyph weight/size: nearest to the request (symbols only).
//   Attributes the facet does not name and the traits do not cover
//   (dimension1/2, state, value, layer, ...) must be 0.

const Rank = struct {
    v: [14]u32,

    fn lessThan(a: Rank, b: Rank) bool {
        for (a.v, b.v) |x, y| {
            if (x != y) return x < y;
        }
        return false;
    }
};

const Ranker = struct {
    cat: *const Catalog,
    facet: Facet,
    traits: Traits,
    /// Appearance ids in chain order.
    chain: [8]u16,
    chain_len: u8,

    fn init(cat: *const Catalog, f: Facet, traits: Traits) Error!Ranker {
        var r: Ranker = .{ .cat = cat, .facet = f, .traits = traits, .chain = undefined, .chain_len = 0 };
        const L = [_][]const u8{ "UIAppearanceLight", "NSAppearanceNameAqua" };
        const D = [_][]const u8{ "UIAppearanceDark", "NSAppearanceNameDarkAqua" };
        const HCL = [_][]const u8{ "UIAppearanceHighContrastLight", "NSAppearanceNameAccessibilityHighContrastAqua" };
        const HCD = [_][]const u8{ "UIAppearanceHighContrastDark", "NSAppearanceNameAccessibilityHighContrastDarkAqua" };
        const HCA = [_][]const u8{ "UIAppearanceHighContrastAny", "NSAppearanceNameAccessibilityHighContrastSystem" };
        const levels: []const []const []const u8 = switch (traits.appearance) {
            .any => &.{},
            .light => &.{&L},
            .dark => &.{&D},
            .high_contrast_light => &.{ &HCL, &L, &HCA },
            .high_contrast_dark => &.{ &HCD, &D, &HCA },
        };
        for (levels) |names| {
            for (names) |n| {
                if (try cat.appearanceId(n)) |id| {
                    if (id != 0) r.push(id);
                }
            }
        }
        r.push(0);
        return r;
    }

    fn push(r: *Ranker, id: u16) void {
        for (r.chain[0..r.chain_len]) |c| if (c == id) return;
        if (r.chain_len < r.chain.len) {
            r.chain[r.chain_len] = id;
            r.chain_len += 1;
        }
    }

    fn exactThenZero(want: u16, got: u16) ?u32 {
        if (got == want) return 0;
        if (got == 0) return 1;
        return null;
    }

    fn rank(r: *const Ranker, key: []const u8) ?Rank {
        const c = r.cat;
        const t = r.traits;
        // Attributes the facet pins, and everything nobody covers, first.
        for (c.key_attrs[0..c.key_len]) |a| {
            const v = c.keyValue(key, a);
            if (r.facet.value(a)) |fv| {
                if (v != fv) return null;
                continue;
            }
            switch (a) {
                Attr.appearance, Attr.idiom, Attr.subtype, Attr.h_size_class, Attr.v_size_class, Attr.direction, Attr.localization, Attr.scale, Attr.display_gamut, Attr.memory_class, Attr.graphics_class, Attr.deployment_target, Attr.glyph_weight, Attr.glyph_size => {},
                else => if (v != 0) return null,
            }
        }
        var out: Rank = .{ .v = [_]u32{0} ** 14 };

        const app = c.keyValue(key, Attr.appearance);
        out.v[0] = for (r.chain[0..r.chain_len], 0..) |id, i| {
            if (id == app) break @intCast(i);
        } else return null;

        const idiom = c.keyValue(key, Attr.idiom);
        out.v[1] = for (t.idioms, 0..) |want, i| {
            if (want == idiom) break @intCast(i);
        } else if (idiom == Idiom.universal) @intCast(t.idioms.len) else return null;

        out.v[2] = exactThenZero(t.subtype, c.keyValue(key, Attr.subtype)) orelse return null;
        out.v[3] = sizeClass(t.h_size_class, c.keyValue(key, Attr.h_size_class)) orelse return null;
        out.v[4] = sizeClass(t.v_size_class, c.keyValue(key, Attr.v_size_class)) orelse return null;
        out.v[5] = exactThenZero(@intFromEnum(t.direction), c.keyValue(key, Attr.direction)) orelse return null;
        out.v[6] = exactThenZero(t.localization, c.keyValue(key, Attr.localization)) orelse return null;

        const s = c.keyValue(key, Attr.scale);
        out.v[7] = if (s == t.scale) 0 else if (s == 0) (if (t.prefer_vector) 1 else 1000) else if (s > t.scale) 10 + @as(u32, s - t.scale) else 100 + @as(u32, t.scale - s);

        const g = c.keyValue(key, Attr.display_gamut);
        out.v[8] = if (g == t.display_gamut) 0 else if (g == 0) 1 else 2;

        out.v[9] = atOrBelow(t.memory_class, c.keyValue(key, Attr.memory_class)) orelse return null;
        out.v[10] = atOrBelow(t.graphics_class, c.keyValue(key, Attr.graphics_class)) orelse return null;
        out.v[11] = atOrBelow(t.deployment_target, c.keyValue(key, Attr.deployment_target)) orelse return null;
        out.v[12] = distance(t.glyph_weight, c.keyValue(key, Attr.glyph_weight));
        out.v[13] = distance(t.glyph_size, c.keyValue(key, Attr.glyph_size));
        return out;
    }

    fn sizeClass(want: u16, got: u16) ?u32 {
        if (got == want) return 0;
        if (got == 0) return 1;
        if (want == 0) return 2;
        return null;
    }

    fn atOrBelow(limit: u16, got: u16) ?u32 {
        if (got > limit) return null;
        return @as(u32, limit) - got;
    }

    fn distance(want: u16, got: u16) u32 {
        if (got == 0) return 0;
        return if (got > want) got - want else want - got;
    }
};

// ── Test builder ───────────────────────────────────────────────────────────

/// Builds a small synthetic Assets.car for tests (key format: appearance,
/// scale, idiom, direction, identifier, element, part, dimension1).
pub const TestCar = struct {
    pub const key_format = [_]u16{ Attr.appearance, Attr.scale, Attr.idiom, Attr.direction, Attr.identifier, Attr.element, Attr.part, Attr.dimension1 };

    b: bom.Builder,
    facet_keys: [16]u32 = undefined,
    facet_vals: [16]u32 = undefined,
    nfacets: usize = 0,
    rend_keys: [32][key_format.len * 2]u8 = undefined,
    rend_vals: [32]u32 = undefined,
    nrend: usize = 0,

    pub fn init(buf: []u8) TestCar {
        return .{ .b = bom.Builder.init(buf) };
    }

    /// Facets must be added in name order.
    pub fn addFacet(self: *TestCar, name: []const u8, id: u16) void {
        var v: [6 + 12]u8 = undefined;
        rendition.putLe16(&v, 0, 0);
        rendition.putLe16(&v, 2, 0);
        rendition.putLe16(&v, 4, 3);
        const toks = [_]u16{ Attr.element, 85, Attr.part, 181, Attr.identifier, id };
        for (toks, 0..) |x, i| rendition.putLe16(&v, 6 + 2 * i, x);
        self.facet_keys[self.nfacets] = self.b.add(name);
        self.facet_vals[self.nfacets] = self.b.add(&v);
        self.nfacets += 1;
    }

    /// `vals` in key_format order; CSI bytes as built by rendition.buildCsi.
    pub fn addRendition(self: *TestCar, vals: [key_format.len]u16, csi: []const u8) void {
        for (vals, 0..) |x, i| rendition.putLe16(&self.rend_keys[self.nrend], i * 2, x);
        self.rend_vals[self.nrend] = self.b.add(csi);
        self.nrend += 1;
    }

    pub fn finish(self: *TestCar) []const u8 {
        // Renditions must be sorted by key bytes for exact lookups.
        var order: [32]usize = undefined;
        for (0..self.nrend) |i| order[i] = i;
        for (1..self.nrend) |i| {
            var j = i;
            while (j > 0 and bom.compareBytes(&self.rend_keys[order[j]], &self.rend_keys[order[j - 1]]) < 0) : (j -= 1) {
                const t = order[j];
                order[j] = order[j - 1];
                order[j - 1] = t;
            }
        }
        var keys: [32]u32 = undefined;
        var vals: [32]u32 = undefined;
        for (0..self.nrend) |i| {
            keys[i] = self.b.add(&self.rend_keys[order[i]]);
            vals[i] = self.rend_vals[order[i]];
        }
        self.b.name("RENDITIONS", self.b.leafTree(keys[0..self.nrend], vals[0..self.nrend]));
        self.b.name("FACETKEYS", self.b.leafTree(self.facet_keys[0..self.nfacets], self.facet_vals[0..self.nfacets]));
        const ak = [_]u32{ self.b.add("UIAppearanceAny"), self.b.add("UIAppearanceDark"), self.b.add("UIAppearanceLight") };
        const av = [_]u32{ self.b.add("\x00\x00"), self.b.add("\x01\x00"), self.b.add("\x04\x00") };
        self.b.name("APPEARANCEKEYS", self.b.leafTree(&ak, &av));
        var kf: [12 + 4 * key_format.len]u8 = undefined;
        @memcpy(kf[0..4], "tmfk");
        rendition.putLe32(&kf, 4, 0);
        rendition.putLe32(&kf, 8, key_format.len);
        for (key_format, 0..) |a, i| rendition.putLe32(&kf, 12 + 4 * i, a);
        self.b.name("KEYFORMAT", self.b.add(&kf));
        var hdr: [436]u8 = [_]u8{0} ** 436;
        @memcpy(hdr[0..4], "RATC");
        rendition.putLe32(&hdr, 4, 1010);
        rendition.putLe32(&hdr, 16, @intCast(self.nrend));
        @memcpy(hdr[20..][0..6], "CoreUI");
        self.b.name("CARHEADER", self.b.add(&hdr));
        return self.b.finish();
    }
};

// ── Tests ──────────────────────────────────────────────────────────────────

const std = @import("std");

const Sample = struct {
    var buf: [64 * 1024]u8 = undefined;
    var csis: [16][256]u8 = undefined;
};

fn sampleCar() ![]const u8 {
    var t = TestCar.init(&Sample.buf);
    t.addFacet("ic_send", 1026);
    t.addFacet("logo", 7);
    // ic_send: 1x and 2x universal, 2x dark, 3x mac, RTL 2x.
    const specs = [_]struct { vals: [8]u16, name: []const u8 }{
        .{ .vals = .{ 0, 1, 0, 0, 1026, 85, 181, 0 }, .name = "send@1x" },
        .{ .vals = .{ 0, 2, 0, 0, 1026, 85, 181, 0 }, .name = "send@2x" },
        .{ .vals = .{ 1, 2, 0, 0, 1026, 85, 181, 0 }, .name = "send-dark@2x" },
        .{ .vals = .{ 0, 3, 7, 0, 1026, 85, 181, 0 }, .name = "send-mac@3x" },
        .{ .vals = .{ 0, 2, 0, 4, 1026, 85, 181, 0 }, .name = "send~rtl@2x" },
        .{ .vals = .{ 0, 0, 0, 0, 7, 85, 181, 0 }, .name = "logo.svg" },
        .{ .vals = .{ 0, 1, 0, 0, 7, 85, 181, 0 }, .name = "logo@1x" },
        .{ .vals = .{ 0, 1, 0, 0, 0, 9, 181, 3 }, .name = "ZZZZPackedAsset-1.0.0-gamut0" },
    };
    for (specs, 0..) |s, i| {
        t.addRendition(s.vals, rendition.buildCsi(&Sample.csis[i], .{ .name = s.name, .width = 1, .height = 1 }));
    }
    return t.finish();
}

fn nameOf(r: ?Rendition) []const u8 {
    return if (r) |x| x.csi.name else "(none)";
}

test "catalog opens and finds facets, appearances and exact keys" {
    const data = try sampleCar();
    const c = try Catalog.open(data);
    try std.testing.expectEqual(@as(u32, 1010), c.header.coreui_version);
    try std.testing.expectEqualStrings("CoreUI", c.header.main_version);
    const f = (try c.facet("ic_send")).?;
    try std.testing.expectEqual(@as(u16, 1026), f.identifier());
    try std.testing.expect((try c.facet("missing")) == null);
    try std.testing.expectEqual(@as(?u16, 1), try c.appearanceId("UIAppearanceDark"));
    var it = try c.renditions();
    var n: usize = 0;
    while (try it.next()) |_| n += 1;
    try std.testing.expectEqual(@as(usize, 8), n);

    // Internal link to the packed atlas resolves by exact key.
    const link: rendition.InternalLink = .{ .rect = .{ .x = 0, .y = 0, .w = 1, .h = 1 }, .layout = 12, .key = "\x01\x00\x09\x00\x02\x00\xb5\x00\x08\x00\x03\x00\x0c\x00\x01\x00\x00\x00\x00\x00" };
    try std.testing.expectEqualStrings("ZZZZPackedAsset-1.0.0-gamut0", nameOf(try c.linkTarget(link)));
}

test "lookup applies scale, appearance, idiom and direction rules" {
    const c = try Catalog.open(try sampleCar());
    try std.testing.expectEqualStrings("send@2x", nameOf(try c.lookup("ic_send", .{ .scale = 2, .idioms = &.{} })));
    try std.testing.expectEqualStrings("send@1x", nameOf(try c.lookup("ic_send", .{ .scale = 1, .idioms = &.{} })));
    // No universal 3x: the next larger does not exist, so the nearest smaller.
    try std.testing.expectEqualStrings("send@2x", nameOf(try c.lookup("ic_send", .{ .scale = 3, .idioms = &.{} })));
    // Mac idiom outranks scale.
    try std.testing.expectEqualStrings("send-mac@3x", nameOf(try c.lookup("ic_send", .{ .scale = 2 })));
    try std.testing.expectEqualStrings("send-dark@2x", nameOf(try c.lookup("ic_send", .{ .scale = 2, .idioms = &.{}, .appearance = .dark })));
    try std.testing.expectEqualStrings("send@2x", nameOf(try c.lookup("ic_send", .{ .scale = 2, .idioms = &.{}, .appearance = .high_contrast_light })));
    try std.testing.expectEqualStrings("send~rtl@2x", nameOf(try c.lookup("ic_send", .{ .scale = 2, .idioms = &.{}, .direction = .right_to_left })));
    // Vector vs wrong-scale bitmap.
    try std.testing.expectEqualStrings("logo@1x", nameOf(try c.lookup("logo", .{ .scale = 2 })));
    try std.testing.expectEqualStrings("logo.svg", nameOf(try c.lookup("logo", .{ .scale = 2, .prefer_vector = true })));
    try std.testing.expectEqualStrings("logo@1x", nameOf(try c.lookup("logo", .{ .scale = 1, .prefer_vector = true })));
    try std.testing.expect((try c.lookup("nope", .{})) == null);
}

test "indexed lookup agrees with the scan" {
    const c = try Catalog.open(try sampleCar());
    var storage: [8]IndexEntry = undefined;
    const ix = try c.buildIndex(&storage);
    for (1..ix.entries.len) |i| try std.testing.expect(ix.entries[i - 1].identifier <= ix.entries[i].identifier);
    const traits = [_]Traits{ .{}, .{ .scale = 1, .idioms = &.{} }, .{ .appearance = .dark, .idioms = &.{} }, .{ .prefer_vector = true } };
    for (traits) |t| {
        for ([_][]const u8{ "ic_send", "logo" }) |n| {
            try std.testing.expectEqualStrings(nameOf(try c.lookup(n, t)), nameOf(try c.lookupIndexed(&ix, n, t)));
        }
    }
}
