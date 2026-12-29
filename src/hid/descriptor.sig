//! HID report descriptors (Device Class Definition for HID 1.11, 6.2.2):
//! parsed into fields a report is read and written by. Shared by the ones
//! that need it: a kernel's USB HID driver, a hid.dll's HidP_ calls, and the
//! gamepad model (gamepad.sig).
//!
//! A Field is one Main item (Input, Output or Feature) with the global and
//! local state it was declared under: its report, bit place, size and count,
//! flags, usages (a list or a range), logical and physical ranges, unit, and
//! the collection it sits in. Collections keep their usage, kind and parent,
//! so a field's top-level application (a gamepad, a joystick) is known.
//!
//! Fixed capacity, no heap: a descriptor larger than the limits is refused
//! (error.TooBig), never cut short silently.

const std = @import("std");

pub const MAX_FIELDS = 96;
pub const MAX_USAGES = 32;
pub const MAX_COLLECTIONS = 32;
pub const MAX_REPORT_IDS = 16;
const MAX_PUSH = 4;
pub const NO_COLLECTION: u8 = 0xFF;

pub const Kind = enum(u2) { input = 0, output = 1, feature = 2 };

/// Main item data bits (6.2.2.5).
pub const CONSTANT: u16 = 1 << 0;
pub const VARIABLE: u16 = 1 << 1;
pub const RELATIVE: u16 = 1 << 2;
pub const WRAP: u16 = 1 << 3;
pub const NONLINEAR: u16 = 1 << 4;
pub const NO_PREFERRED: u16 = 1 << 5;
pub const NULL_STATE: u16 = 1 << 6;
pub const VOLATILE: u16 = 1 << 7;
pub const BUFFERED_BYTES: u16 = 1 << 8;

pub const COLLECTION_PHYSICAL: u8 = 0;
pub const COLLECTION_APPLICATION: u8 = 1;
pub const COLLECTION_LOGICAL: u8 = 2;

pub const Error = error{ TooBig, Malformed };

pub const Field = struct {
    kind: Kind,
    report_id: u8,
    /// Bit place in the report, after the report ID byte when IDs are used.
    bit: u32,
    size: u8,
    count: u16,
    flags: u16,
    page: u16,
    /// A range (usage_min..usage_max), or a list (usages[0..usage_n]).
    is_range: bool,
    usage_min: u16,
    usage_max: u16,
    usages: [MAX_USAGES]u16,
    usage_n: u8,
    /// Usages from another page (an extended 32-bit usage): their page.
    usage_pages: [MAX_USAGES]u16,
    logical_min: i32,
    logical_max: i32,
    physical_min: i32,
    physical_max: i32,
    unit: u32,
    unit_exp: i8,
    collection: u8,

    pub fn isVariable(f: *const Field) bool {
        return f.flags & VARIABLE != 0;
    }
    pub fn isConstant(f: *const Field) bool {
        return f.flags & CONSTANT != 0;
    }

    /// The usage of element `i` (a variable field: one usage per element;
    /// the last one repeats, as 6.2.2.8 says).
    pub fn usageAt(f: *const Field, i: u16) u16 {
        if (f.is_range) {
            const u = @as(u32, f.usage_min) + i;
            return @intCast(@min(u, f.usage_max));
        }
        if (f.usage_n == 0) return 0;
        return f.usages[@min(i, f.usage_n - 1)];
    }
    pub fn pageAt(f: *const Field, i: u16) u16 {
        if (f.is_range or f.usage_n == 0) return f.page;
        const p = f.usage_pages[@min(i, f.usage_n - 1)];
        return if (p != 0) p else f.page;
    }

    /// Whether the logical values are signed (a negative minimum).
    pub fn signed(f: *const Field) bool {
        return f.logical_min < 0;
    }

    /// Element `i`'s raw value in `report`, the report as the device sends
    /// it (starting with its ID byte when the device uses IDs; Windows'
    /// reports, which always start with one, are passed from their second
    /// byte when it does not), sign-extended when the range is signed.
    pub fn value(f: *const Field, report: []const u8, i: u16) i32 {
        const raw = readBits(report, f.bit + @as(u32, i) * f.size, f.size);
        if (f.signed() and f.size < 32) return signExtend(raw, f.size);
        return @bitCast(raw);
    }

    /// Writes element `i`'s value (an output or feature report being made).
    pub fn put(f: *const Field, report: []u8, i: u16, v: i32) void {
        writeBits(report, f.bit + @as(u32, i) * f.size, f.size, @bitCast(v));
    }
};

pub const Collection = struct {
    parent: u8,
    kind: u8,
    page: u16,
    usage: u16,
};

pub const Descriptor = struct {
    fields: [MAX_FIELDS]Field = undefined,
    field_n: u8 = 0,
    collections: [MAX_COLLECTIONS]Collection = undefined,
    collection_n: u8 = 0,
    /// Whether reports start with a report ID byte.
    uses_ids: bool = false,
    /// Bits of each report, by kind and ID (IDs as found, in order).
    ids: [MAX_REPORT_IDS]u8 = undefined,
    id_n: u8 = 0,
    bits: [3][MAX_REPORT_IDS]u32 = [_][MAX_REPORT_IDS]u32{[_]u32{0} ** MAX_REPORT_IDS} ** 3,

    fn idSlot(d: *Descriptor, id: u8) Error!u8 {
        for (d.ids[0..d.id_n], 0..) |x, i| if (x == id) return @intCast(i);
        if (d.id_n == MAX_REPORT_IDS) return error.TooBig;
        d.ids[d.id_n] = id;
        d.id_n += 1;
        return d.id_n - 1;
    }

    /// A report's length as Windows counts it (HidP's
    /// InputReportByteLength: the ID byte included, a zero one when the
    /// device uses no IDs); the longest of the kind with `id` null.
    pub fn reportBytes(d: *const Descriptor, kind: Kind, id: ?u8) u32 {
        var best: u32 = 0;
        for (d.ids[0..d.id_n], 0..) |x, i| {
            if (id != null and id.? != x) continue;
            const b = d.bits[@intFromEnum(kind)][i];
            if (b == 0) continue;
            best = @max(best, (b + 7) / 8);
        }
        if (best == 0) return 0;
        // (the ID byte is in the bits when IDs are used; without them the
        // device sends none, and Windows still counts one, a zero)
        return if (d.uses_ids) best else best + 1;
    }

    /// The top-level collection's usage page and usage (an application
    /// collection: what the device is).
    pub fn topUsage(d: *const Descriptor) struct { page: u16, usage: u16 } {
        for (d.collections[0..d.collection_n]) |col| {
            if (col.parent == NO_COLLECTION) return .{ .page = col.page, .usage = col.usage };
        }
        return .{ .page = 0, .usage = 0 };
    }

    /// The fields of a report: kind and ID (any ID when IDs are not used).
    pub fn fieldsOf(d: *const Descriptor, kind: Kind, id: u8) FieldIter {
        return .{ .d = d, .kind = kind, .id = id };
    }
};

pub const FieldIter = struct {
    d: *const Descriptor,
    kind: Kind,
    id: u8,
    at: u8 = 0,
    pub fn next(it: *FieldIter) ?*const Field {
        while (it.at < it.d.field_n) {
            const f = &it.d.fields[it.at];
            it.at += 1;
            if (f.kind == it.kind and (!it.d.uses_ids or f.report_id == it.id)) return f;
        }
        return null;
    }
};

const Globals = struct {
    page: u16 = 0,
    logical_min: i32 = 0,
    logical_max: i32 = 0,
    physical_min: i32 = 0,
    physical_max: i32 = 0,
    unit_exp: i8 = 0,
    unit: u32 = 0,
    size: u8 = 0,
    id: u8 = 0,
    count: u16 = 0,
    logical_max_raw: u32 = 0,
    logical_max_size: u8 = 0,
};

const Locals = struct {
    usages: [MAX_USAGES]u16 = undefined,
    pages: [MAX_USAGES]u16 = undefined,
    n: u8 = 0,
    min: u32 = 0,
    max: u32 = 0,
    min_set: bool = false,
    max_set: bool = false,
};

fn itemData(desc: []const u8, at: usize, size: usize) u32 {
    var v: u32 = 0;
    var i: usize = 0;
    while (i < size) : (i += 1) v |= @as(u32, desc[at + i]) << @intCast(i * 8);
    return v;
}

fn signExtend(v: u32, bits: anytype) i32 {
    const b: u5 = @intCast(bits);
    if (bits == 0 or bits >= 32) return @bitCast(v);
    const shift: u5 = @intCast(32 - @as(u32, b));
    return @as(i32, @bitCast(v << shift)) >> shift;
}

pub fn readBits(bytes: []const u8, bit: u32, size: u8) u32 {
    var v: u32 = 0;
    var i: u32 = 0;
    while (i < size) : (i += 1) {
        const at = bit + i;
        if (at / 8 >= bytes.len) break;
        if ((bytes[at / 8] >> @intCast(at % 8)) & 1 != 0) v |= @as(u32, 1) << @intCast(i);
    }
    return v;
}

pub fn writeBits(bytes: []u8, bit: u32, size: u8, v: u32) void {
    var i: u32 = 0;
    while (i < size) : (i += 1) {
        const at = bit + i;
        if (at / 8 >= bytes.len) break;
        const m: u8 = @as(u8, 1) << @intCast(at % 8);
        if ((v >> @intCast(i)) & 1 != 0) bytes[at / 8] |= m else bytes[at / 8] &= ~m;
    }
}

/// Parses `desc` into `out` (its earlier contents replaced).
pub fn parse(desc: []const u8, out: *Descriptor) Error!void {
    out.* = .{};
    var g: Globals = .{};
    var stack: [MAX_PUSH]Globals = undefined;
    var sp: u8 = 0;
    var l: Locals = .{};
    var coll: u8 = NO_COLLECTION;
    var at: usize = 0;
    while (at < desc.len) {
        const b = desc[at];
        if (b == 0xFE) { // a long item: skipped (none are defined)
            if (at + 2 >= desc.len) return error.Malformed;
            at += 3 + desc[at + 1];
            continue;
        }
        const size: usize = switch (b & 3) {
            0 => 0,
            1 => 1,
            2 => 2,
            else => 4,
        };
        if (at + 1 + size > desc.len) return error.Malformed;
        const data = itemData(desc, at + 1, size);
        const sdata = signExtend(data, size * 8);
        const kind = (b >> 2) & 3;
        const tag = b >> 4;
        at += 1 + size;
        switch (kind) {
            0 => switch (tag) { // main
                0x8, 0x9, 0xB => {
                    const k: Kind = switch (tag) {
                        0x8 => .input,
                        0x9 => .output,
                        else => .feature,
                    };
                    try addField(out, k, &g, &l, @truncate(data), coll);
                    l = .{};
                },
                0xA => { // collection
                    if (out.collection_n == MAX_COLLECTIONS) return error.TooBig;
                    const usage: u16 = if (l.n > 0) l.usages[0] else if (l.min_set) @truncate(l.min) else 0;
                    const page: u16 = if (l.n > 0 and l.pages[0] != 0) l.pages[0] else g.page;
                    out.collections[out.collection_n] = .{ .parent = coll, .kind = @truncate(data), .page = page, .usage = usage };
                    coll = out.collection_n;
                    out.collection_n += 1;
                    l = .{};
                },
                0xC => { // end collection
                    if (coll == NO_COLLECTION) return error.Malformed;
                    coll = out.collections[coll].parent;
                    l = .{};
                },
                else => return error.Malformed,
            },
            1 => switch (tag) { // global
                0x0 => g.page = @truncate(data),
                0x1 => g.logical_min = sdata,
                0x2 => {
                    g.logical_max = sdata;
                    g.logical_max_raw = data;
                    g.logical_max_size = @intCast(size * 8);
                },
                0x3 => g.physical_min = sdata,
                0x4 => g.physical_max = sdata,
                0x5 => g.unit_exp = @truncate(@as(i32, @bitCast(signExtend(data & 0xF, 4)))),
                0x6 => g.unit = data,
                0x7 => g.size = @truncate(data),
                0x8 => {
                    if (data == 0) return error.Malformed;
                    g.id = @truncate(data);
                    out.uses_ids = true;
                },
                0x9 => g.count = @truncate(data),
                0xA => {
                    if (sp == MAX_PUSH) return error.TooBig;
                    stack[sp] = g;
                    sp += 1;
                },
                0xB => {
                    if (sp == 0) return error.Malformed;
                    sp -= 1;
                    g = stack[sp];
                },
                else => {},
            },
            2 => switch (tag) { // local
                0x0 => {
                    if (l.n == MAX_USAGES) return error.TooBig;
                    l.usages[l.n] = @truncate(data);
                    l.pages[l.n] = if (size == 4) @truncate(data >> 16) else 0;
                    l.n += 1;
                },
                0x1 => {
                    l.min = data;
                    l.min_set = true;
                },
                0x2 => {
                    l.max = data;
                    l.max_set = true;
                },
                else => {}, // designators, strings, delimiters
            },
            else => return error.Malformed,
        }
    }
    if (coll != NO_COLLECTION) return error.Malformed;
}

fn addField(out: *Descriptor, k: Kind, g: *const Globals, l: *const Locals, flags: u16, coll: u8) Error!void {
    if (out.field_n == MAX_FIELDS) return error.TooBig;
    const slot = try out.idSlot(g.id);
    const bits = &out.bits[@intFromEnum(k)][slot];
    // (with IDs, the first byte is the ID: fields start after it)
    if (bits.* == 0 and out.uses_ids) bits.* = 8;
    // A logical maximum written unsigned (0xFF in one byte with a minimum
    // of 0) is positive; read as signed it would not be.
    var lmax = g.logical_max;
    if (g.logical_min >= 0 and lmax < 0 and g.logical_max_size < 32) lmax = @intCast(g.logical_max_raw);
    var pmin = g.physical_min;
    var pmax = g.physical_max;
    if (pmin == 0 and pmax == 0) {
        pmin = g.logical_min;
        pmax = lmax;
    }
    var f: Field = .{
        .kind = k,
        .report_id = g.id,
        .bit = bits.*,
        .size = g.size,
        .count = g.count,
        .flags = flags,
        .page = g.page,
        .is_range = l.n == 0 and (l.min_set or l.max_set),
        .usage_min = @truncate(l.min),
        .usage_max = @truncate(if (l.max_set) l.max else l.min),
        .usages = undefined,
        .usage_n = l.n,
        .usage_pages = undefined,
        .logical_min = g.logical_min,
        .logical_max = lmax,
        .physical_min = pmin,
        .physical_max = pmax,
        .unit = g.unit,
        .unit_exp = g.unit_exp,
        .collection = coll,
    };
    @memcpy(f.usages[0..l.n], l.usages[0..l.n]);
    @memcpy(f.usage_pages[0..l.n], l.pages[0..l.n]);
    bits.* += @as(u32, g.size) * g.count;
    out.fields[out.field_n] = f;
    out.field_n += 1;
}

test {
    _ = @import("descriptor_test.sig");
}
