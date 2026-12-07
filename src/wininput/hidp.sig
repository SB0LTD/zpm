//! hid.dll's HidP_* answers, the model: capabilities, button and value
//! caps, and reading and writing reports, from a parsed descriptor
//! (hid/descriptor.sig). The DLL keeps the descriptors ("preparsed data")
//! and the device handles.
//!
//! - Structures as hidpi.h lays them out (the same for 32- and 64-bit).
//! - Reports are Windows': the first byte is the report ID, a zero one when
//!   the device uses none; their length must be the caps' length.
//! - A button is a one-bit variable element (logical 0..1) or any array
//!   field's usage; every other variable field is a value. Each field
//!   with a usage range is one caps entry; a list gives one per usage (a
//!   field with one usage and several elements is a value array).
//! - Data indices count the caps' usages in the descriptor's order, each
//!   report kind from 0.
//! - Link collections are the descriptor's collections in order (0: the
//!   top-level one); a LinkCollection of 0 in a query means any.
//!
//! Written from Microsoft's published hidpi.h documentation; no code of it.

const std = @import("std");
const hid = @import("hid").descriptor;

pub const STATUS_SUCCESS: u32 = 0x0011_0000;
pub const STATUS_NULL: u32 = 0x8011_0001;
pub const STATUS_INVALID_PREPARSED_DATA: u32 = 0xC011_0001;
pub const STATUS_INVALID_REPORT_TYPE: u32 = 0xC011_0002;
pub const STATUS_INVALID_REPORT_LENGTH: u32 = 0xC011_0003;
pub const STATUS_USAGE_NOT_FOUND: u32 = 0xC011_0004;
pub const STATUS_VALUE_OUT_OF_RANGE: u32 = 0xC011_0005;
pub const STATUS_BAD_LOG_PHY_VALUES: u32 = 0xC011_0006;
pub const STATUS_BUFFER_TOO_SMALL: u32 = 0xC011_0007;
pub const STATUS_INCOMPATIBLE_REPORT_ID: u32 = 0xC011_000A;
pub const STATUS_REPORT_DOES_NOT_EXIST: u32 = 0xC011_0010;

/// HIDP_REPORT_TYPE
pub fn kindOf(report_type: u32) ?hid.Kind {
    return switch (report_type) {
        0 => .input,
        1 => .output,
        2 => .feature,
        else => null,
    };
}

pub const Caps = extern struct {
    usage: u16,
    usage_page: u16,
    input_report_bytes: u16,
    output_report_bytes: u16,
    feature_report_bytes: u16,
    reserved: [17]u16 = [_]u16{0} ** 17,
    link_collection_nodes: u16,
    /// Button caps, value caps and data indices of input, output, feature.
    counts: [3][3]u16,
};

pub const Range = extern struct { usage_min: u16, usage_max: u16, string_min: u16 = 0, string_max: u16 = 0, designator_min: u16 = 0, designator_max: u16 = 0, data_index_min: u16, data_index_max: u16 };

const CapsHead = extern struct {
    usage_page: u16,
    report_id: u8,
    is_alias: u8 = 0,
    bit_field: u16,
    link_collection: u16,
    link_usage: u16,
    link_usage_page: u16,
    is_range: u8,
    is_string_range: u8 = 0,
    is_designator_range: u8 = 0,
    is_absolute: u8,
};

pub const ButtonCaps = extern struct {
    head: CapsHead,
    report_count: u16,
    reserved2: u16 = 0,
    reserved: [9]u32 = [_]u32{0} ** 9,
    /// Range or NotRange (usage, -, string, -, designator, -, data index, -):
    /// a single usage is a range of one, the same places.
    range: Range,
};

pub const ValueCaps = extern struct {
    head: CapsHead,
    has_null: u8,
    reserved: u8 = 0,
    bit_size: u16,
    report_count: u16,
    reserved2: [5]u16 = [_]u16{0} ** 5,
    units_exp: u32,
    units: u32,
    logical_min: i32,
    logical_max: i32,
    physical_min: i32,
    physical_max: i32,
    range: Range,
};

comptime {
    std.debug.assert(@sizeOf(Caps) == 64);
    std.debug.assert(@sizeOf(ButtonCaps) == 72);
    std.debug.assert(@sizeOf(ValueCaps) == 72);
}

// ── Caps entries: walking a descriptor as Windows numbers it ────────────────

fn isButtonField(f: *const hid.Field) bool {
    if (!f.isVariable()) return true;
    return f.size == 1 and f.logical_min == 0 and f.logical_max == 1;
}

/// One caps entry: a field, which of its usages (a list's own one), and
/// its data indices.
pub const Entry = struct {
    field: *const hid.Field,
    button: bool,
    /// For a list: the usage's place. A range (or a value array): 0.
    sub: u16,
    single: bool,
    index: u16,
    index_n: u16,

    pub fn usageMin(e: *const Entry) u16 {
        return if (e.field.is_range) e.field.usage_min else e.field.usageAt(e.sub);
    }
    pub fn usageMax(e: *const Entry) u16 {
        return if (e.field.is_range) e.field.usage_max else e.field.usageAt(e.sub);
    }
    pub fn page(e: *const Entry) u16 {
        return e.field.pageAt(e.sub);
    }
    pub fn has(e: *const Entry, usage: u16) bool {
        return usage >= e.usageMin() and usage <= e.usageMax();
    }
};

pub const Entries = struct {
    d: *const hid.Descriptor,
    kind: hid.Kind,
    at: u8 = 0,
    sub: u16 = 0,
    index: u16 = 0,

    pub fn next(it: *Entries) ?Entry {
        while (it.at < it.d.field_n) {
            const f = &it.d.fields[it.at];
            if (f.kind != it.kind or f.isConstant() or (f.usage_n == 0 and !f.is_range)) {
                it.at += 1;
                it.sub = 0;
                continue;
            }
            const button = isButtonField(f);
            // a list of several usages: one entry each
            const listed = !f.is_range and f.usage_n > 1;
            const e_sub = it.sub;
            // (a range: an index per usage; a listed usage or a value array: one)
            const n: u16 = if (f.is_range) f.usage_max - f.usage_min + 1 else 1;
            const e: Entry = .{ .field = f, .button = button, .sub = e_sub, .single = !f.is_range, .index = it.index, .index_n = n };
            it.index += n;
            if (listed and it.sub + 1 < f.usage_n) {
                it.sub += 1;
            } else {
                it.at += 1;
                it.sub = 0;
            }
            return e;
        }
        return null;
    }
};

pub fn entries(d: *const hid.Descriptor, kind: hid.Kind) Entries {
    return .{ .d = d, .kind = kind };
}

fn head(d: *const hid.Descriptor, e: *const Entry) CapsHead {
    const f = e.field;
    const col = if (f.collection != hid.NO_COLLECTION and f.collection < d.collection_n) d.collections[f.collection] else hid.Collection{ .parent = 0, .kind = 0, .page = 0, .usage = 0 };
    return .{
        .usage_page = e.page(),
        .report_id = if (d.uses_ids) f.report_id else 0,
        .bit_field = @truncate(f.flags),
        .link_collection = if (f.collection == hid.NO_COLLECTION) 0 else f.collection,
        .link_usage = col.usage,
        .link_usage_page = col.page,
        .is_range = @intFromBool(!e.single),
        .is_absolute = @intFromBool(f.flags & hid.RELATIVE == 0),
    };
}

fn range(e: *const Entry) Range {
    return .{ .usage_min = e.usageMin(), .usage_max = e.usageMax(), .data_index_min = e.index, .data_index_max = e.index + e.index_n - 1 };
}

// ── The calls ───────────────────────────────────────────────────────────────

/// HidP_GetCaps
pub fn getCaps(d: *const hid.Descriptor, out: *Caps) u32 {
    const top = d.topUsage();
    var counts = [_][3]u16{[_]u16{0} ** 3} ** 3;
    for ([_]hid.Kind{ .input, .output, .feature }) |k| {
        var it = entries(d, k);
        while (it.next()) |e| {
            const c = &counts[@intFromEnum(k)];
            if (e.button) c[0] += 1 else c[1] += 1;
            c[2] += e.index_n;
        }
    }
    out.* = .{
        .usage = top.usage,
        .usage_page = top.page,
        .input_report_bytes = @intCast(d.reportBytes(.input, null)),
        .output_report_bytes = @intCast(d.reportBytes(.output, null)),
        .feature_report_bytes = @intCast(d.reportBytes(.feature, null)),
        .link_collection_nodes = d.collection_n,
        .counts = counts,
    };
    return STATUS_SUCCESS;
}

/// HidP_GetButtonCaps / HidP_GetValueCaps (*n: room in, written out).
pub fn getButtonCaps(d: *const hid.Descriptor, kind: hid.Kind, out: []ButtonCaps, n: *u16) u32 {
    var w: u16 = 0;
    var it = entries(d, kind);
    while (it.next()) |e| {
        if (!e.button) continue;
        if (w < n.* and w < out.len) out[w] = .{ .head = head(d, &e), .report_count = e.field.count, .range = range(&e) };
        w += 1;
    }
    const room = n.*;
    n.* = @min(w, room);
    if (w == 0) return STATUS_USAGE_NOT_FOUND;
    return if (w > room) STATUS_BUFFER_TOO_SMALL else STATUS_SUCCESS;
}

pub fn getValueCaps(d: *const hid.Descriptor, kind: hid.Kind, out: []ValueCaps, n: *u16) u32 {
    var w: u16 = 0;
    var it = entries(d, kind);
    while (it.next()) |e| {
        if (e.button) continue;
        const f = e.field;
        if (w < n.* and w < out.len) out[w] = .{
            .head = head(d, &e),
            .has_null = @intFromBool(f.flags & hid.NULL_STATE != 0),
            .bit_size = f.size,
            .report_count = if (e.single and f.usage_n > 1) 1 else f.count,
            .units_exp = @bitCast(@as(i32, f.unit_exp)),
            .units = f.unit,
            .logical_min = f.logical_min,
            .logical_max = f.logical_max,
            .physical_min = f.physical_min,
            .physical_max = f.physical_max,
            .range = range(&e),
        };
        w += 1;
    }
    const room = n.*;
    n.* = @min(w, room);
    if (w == 0) return STATUS_USAGE_NOT_FOUND;
    return if (w > room) STATUS_BUFFER_TOO_SMALL else STATUS_SUCCESS;
}

/// The report's ID and its bytes as the descriptor places fields (Windows'
/// zero ID byte dropped when the device uses none), or the status.
fn body(d: *const hid.Descriptor, kind: hid.Kind, report: []const u8) union(enum) { ok: struct { id: u8, bytes: []const u8 }, err: u32 } {
    if (report.len == 0) return .{ .err = STATUS_INVALID_REPORT_LENGTH };
    const want = d.reportBytes(kind, null);
    if (want == 0) return .{ .err = STATUS_REPORT_DOES_NOT_EXIST };
    if (report.len != want) return .{ .err = STATUS_INVALID_REPORT_LENGTH };
    if (!d.uses_ids) {
        if (report[0] != 0) return .{ .err = STATUS_INCOMPATIBLE_REPORT_ID };
        return .{ .ok = .{ .id = 0, .bytes = report[1..] } };
    }
    if (d.reportBytes(kind, report[0]) == 0) return .{ .err = STATUS_REPORT_DOES_NOT_EXIST };
    return .{ .ok = .{ .id = report[0], .bytes = report } };
}

fn linkMatches(f: *const hid.Field, link: u16) bool {
    return link == 0 or f.collection == link;
}

/// HidP_GetUsages: the buttons of `page` that are on in the report.
pub fn getUsages(d: *const hid.Descriptor, kind: hid.Kind, page: u16, link: u16, out: []u16, n: *u32, report: []const u8) u32 {
    const b = switch (body(d, kind, report)) {
        .ok => |v| v,
        .err => |e| return e,
    };
    var w: u32 = 0;
    var any = false;
    var it = d.fieldsOf(kind, b.id);
    while (it.next()) |f| {
        if (f.isConstant() or !isButtonField(f) or !linkMatches(f, link)) continue;
        if (f.page != page and !(!f.is_range and f.usage_n > 0 and f.pageAt(0) == page)) continue;
        any = true;
        var i: u16 = 0;
        while (i < f.count) : (i += 1) {
            var u: u16 = 0;
            if (f.isVariable()) {
                if (f.value(b.bytes, i) == 0 or f.pageAt(i) != page) continue;
                u = f.usageAt(i);
            } else {
                // an array: each element names a usage (its index past the minimum)
                const v = f.value(b.bytes, i);
                if (v < f.logical_min or v > f.logical_max) continue;
                const k: u16 = @intCast(v - f.logical_min);
                if (!f.is_range and k >= f.usage_n) continue;
                u = f.usageAt(k);
                if (u == 0) continue;
            }
            if (w < n.* and w < out.len) out[w] = u;
            w += 1;
        }
    }
    if (!any) return STATUS_USAGE_NOT_FOUND;
    const room = n.*;
    n.* = @min(w, room);
    return if (w > room) STATUS_BUFFER_TOO_SMALL else STATUS_SUCCESS;
}

/// HidP_MaxUsageListLength
pub fn maxUsageListLength(d: *const hid.Descriptor, kind: hid.Kind, page: u16) u32 {
    var n: u32 = 0;
    for (d.fields[0..d.field_n]) |*f| {
        if (f.kind != kind or f.isConstant() or !isButtonField(f)) continue;
        if (page != 0 and f.page != page) continue;
        n += f.count;
    }
    return n;
}

fn findValue(d: *const hid.Descriptor, kind: hid.Kind, id: u8, page: u16, link: u16, usage: u16) ?struct { f: *const hid.Field, i: u16 } {
    var it = d.fieldsOf(kind, id);
    while (it.next()) |f| {
        if (f.isConstant() or isButtonField(f) or !linkMatches(f, link)) continue;
        var i: u16 = 0;
        const n: u16 = if (f.is_range) f.usage_max - f.usage_min + 1 else @max(f.usage_n, 1);
        while (i < @min(n, f.count)) : (i += 1) {
            if (f.pageAt(i) == page and f.usageAt(i) == usage) return .{ .f = f, .i = i };
        }
    }
    return null;
}

/// HidP_GetUsageValue: the raw value (unsigned bits, as Windows gives it).
pub fn getUsageValue(d: *const hid.Descriptor, kind: hid.Kind, page: u16, link: u16, usage: u16, out: *u32, report: []const u8) u32 {
    const b = switch (body(d, kind, report)) {
        .ok => |v| v,
        .err => |e| return e,
    };
    const at = findValue(d, kind, b.id, page, link, usage) orelse return STATUS_USAGE_NOT_FOUND;
    out.* = hid.readBits(b.bytes, at.f.bit + @as(u32, at.i) * at.f.size, at.f.size);
    return STATUS_SUCCESS;
}

/// HidP_GetScaledUsageValue: the value in the physical range.
pub fn getScaledUsageValue(d: *const hid.Descriptor, kind: hid.Kind, page: u16, link: u16, usage: u16, out: *i32, report: []const u8) u32 {
    const b = switch (body(d, kind, report)) {
        .ok => |v| v,
        .err => |e| return e,
    };
    const at = findValue(d, kind, b.id, page, link, usage) orelse return STATUS_USAGE_NOT_FOUND;
    const f = at.f;
    if (f.logical_max <= f.logical_min or f.physical_max <= f.physical_min) return STATUS_BAD_LOG_PHY_VALUES;
    const v = f.value(b.bytes, at.i);
    if (v < f.logical_min or v > f.logical_max) {
        out.* = 0;
        return if (f.flags & hid.NULL_STATE != 0) STATUS_NULL else STATUS_VALUE_OUT_OF_RANGE;
    }
    const lspan: i64 = @as(i64, f.logical_max) - f.logical_min;
    const pspan: i64 = @as(i64, f.physical_max) - f.physical_min;
    out.* = @intCast(@divTrunc((@as(i64, v) - f.logical_min) * pspan, lspan) + f.physical_min);
    return STATUS_SUCCESS;
}

/// HidP_InitializeReportForID
pub fn initializeReport(d: *const hid.Descriptor, kind: hid.Kind, id: u8, report: []u8) u32 {
    const want = d.reportBytes(kind, null);
    if (want == 0) return STATUS_REPORT_DOES_NOT_EXIST;
    if (report.len != want) return STATUS_INVALID_REPORT_LENGTH;
    if (d.uses_ids and d.reportBytes(kind, id) == 0) return STATUS_REPORT_DOES_NOT_EXIST;
    if (!d.uses_ids and id != 0) return STATUS_REPORT_DOES_NOT_EXIST;
    @memset(report, 0);
    report[0] = id;
    return STATUS_SUCCESS;
}

/// HidP_SetUsageValue (an output or feature report being made).
pub fn setUsageValue(d: *const hid.Descriptor, kind: hid.Kind, page: u16, link: u16, usage: u16, v: u32, report: []u8) u32 {
    const want = d.reportBytes(kind, null);
    if (want == 0) return STATUS_REPORT_DOES_NOT_EXIST;
    if (report.len != want) return STATUS_INVALID_REPORT_LENGTH;
    const id: u8 = if (d.uses_ids) report[0] else 0;
    if (!d.uses_ids and id != 0) return STATUS_INCOMPATIBLE_REPORT_ID;
    const at = findValue(d, kind, id, page, link, usage) orelse return STATUS_USAGE_NOT_FOUND;
    const bytes = if (d.uses_ids) report else report[1..];
    hid.writeBits(bytes, at.f.bit + @as(u32, at.i) * at.f.size, at.f.size, v);
    return STATUS_SUCCESS;
}

/// What the "specific" caps calls filter on (0: any).
pub const Filter = struct { page: u16 = 0, link: u16 = 0, usage: u16 = 0 };

fn passes(e: *const Entry, f: Filter) bool {
    if (f.page != 0 and e.page() != f.page) return false;
    if (f.link != 0 and e.field.collection != f.link) return false;
    if (f.usage != 0 and !e.has(f.usage)) return false;
    return true;
}

/// HidP_GetSpecificButtonCaps / HidP_GetSpecificValueCaps.
pub fn getSpecificButtonCaps(d: *const hid.Descriptor, kind: hid.Kind, f: Filter, out: []ButtonCaps, n: *u16) u32 {
    var w: u16 = 0;
    var it = entries(d, kind);
    while (it.next()) |e| {
        if (!e.button or !passes(&e, f)) continue;
        if (w < n.* and w < out.len) out[w] = .{ .head = head(d, &e), .report_count = e.field.count, .range = range(&e) };
        w += 1;
    }
    const room = n.*;
    n.* = @min(w, room);
    if (w == 0) return STATUS_USAGE_NOT_FOUND;
    return if (w > room) STATUS_BUFFER_TOO_SMALL else STATUS_SUCCESS;
}

pub fn getSpecificValueCaps(d: *const hid.Descriptor, kind: hid.Kind, f: Filter, out: []ValueCaps, n: *u16) u32 {
    // (the full list, then the ones that pass, in order)
    var all: [hid.MAX_FIELDS]ValueCaps = undefined;
    var m: u16 = all.len;
    _ = getValueCaps(d, kind, &all, &m);
    var w: u16 = 0;
    var it = entries(d, kind);
    var k: u16 = 0;
    while (it.next()) |e| {
        if (e.button) continue;
        defer k += 1;
        if (k >= m or !passes(&e, f)) continue;
        if (w < n.* and w < out.len) out[w] = all[k];
        w += 1;
    }
    const room = n.*;
    n.* = @min(w, room);
    if (w == 0) return STATUS_USAGE_NOT_FOUND;
    return if (w > room) STATUS_BUFFER_TOO_SMALL else STATUS_SUCCESS;
}

/// HIDP_DATA: a data index and a button's on (1) or a value's raw bits.
pub const Data = extern struct { index: u16, reserved: u16 = 0, value: u32 };

/// HidP_MaxDataListLength: every data index of the kind.
pub fn maxDataListLength(d: *const hid.Descriptor, kind: hid.Kind) u32 {
    var n: u32 = 0;
    var it = entries(d, kind);
    while (it.next()) |e| n += e.index_n;
    return n;
}

/// HidP_GetData: the buttons that are on and every value, by data index.
pub fn getData(d: *const hid.Descriptor, kind: hid.Kind, out: []Data, n: *u32, report: []const u8) u32 {
    const b = switch (body(d, kind, report)) {
        .ok => |v| v,
        .err => |e| return e,
    };
    var w: u32 = 0;
    var it = entries(d, kind);
    while (it.next()) |e| {
        const f = e.field;
        if (d.uses_ids and f.report_id != b.id) continue;
        if (!e.button) {
            // (a value: its own element, the first of an array)
            const el: u16 = if (e.single) e.sub else 0;
            if (w < n.* and w < out.len) out[w] = .{ .index = e.index, .value = hid.readBits(b.bytes, f.bit + @as(u32, el) * f.size, f.size) };
            w += 1;
            continue;
        }
        var i: u16 = 0;
        while (i < f.count) : (i += 1) {
            var u: u16 = 0;
            if (f.isVariable()) {
                if (e.single and i != e.sub) continue;
                if (f.value(b.bytes, i) == 0) continue;
                u = f.usageAt(i);
            } else {
                const v = f.value(b.bytes, i);
                if (v < f.logical_min or v > f.logical_max) continue;
                const k: u16 = @intCast(v - f.logical_min);
                if (!f.is_range and k >= f.usage_n) continue;
                u = f.usageAt(k);
                if (u == 0 or (e.single and k != e.sub)) continue;
            }
            if (!e.has(u)) continue;
            if (w < n.* and w < out.len) out[w] = .{ .index = e.index + (u - e.usageMin()), .value = 1 };
            w += 1;
        }
    }
    const room = n.*;
    n.* = @min(w, room);
    return if (w > room) STATUS_BUFFER_TOO_SMALL else STATUS_SUCCESS;
}

test {
    _ = @import("hidp_test.sig");
}
