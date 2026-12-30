//! Object files made by other compilers: their `.debug$T` and `.debug$S` sections become part of
//! one PDB. Equal types become one; what pointed at types, paths and scopes is written anew.
//!
//! First `addTypes`, then an `Object` that gets every `.debug$S` section: all of them with
//! `scan`, then all of them with `add`. Relocations are applied before, to the sections' bytes:
//! offsets in the image's sections and their numbers. Code that is not in the image has section 0
//! and is left out here.

const std = @import("std");
const cv = @import("cv.sig");
const types = @import("types.sig");
const names = @import("names.sig");
const root = @import("pdb.sig");

pub const Error = error{
    NoSpace,
    TooLong,
    Invalid,
    /// Types in a separate PDB or in a precompiled header, or records of an unknown kind.
    Unsupported,
};

const Remap = struct {
    record: []u8,
    map: []const u32,
    bad: bool = false,

    pub fn at(r: *Remap, position: usize) void {
        const old = cv.get(u32, r.record, position);
        if (old < cv.first_index) return;
        const i = old - cv.first_index;
        if (i >= r.map.len) {
            r.bad = true;
            return;
        }
        cv.put(u32, r.record, position, r.map[i]);
    }
};

/// The records of a section or subsection.
const Records = struct {
    bytes: []const u8,
    n: usize = 0,

    fn next(r: *Records) error{Invalid}!?[]const u8 {
        const left = r.bytes[r.n..];
        // Some compilers pad the end.
        if (left.len < 4) return null;
        const len = @as(usize, cv.get(u16, left, 0)) + 2;
        if (len < 4 or len > left.len) return error.Invalid;
        r.n += len;
        return left[0..len];
    }
};

fn body(section: []const u8) error{ Invalid, Unsupported }![]const u8 {
    if (section.len < 4) return error.Invalid;
    if (cv.get(u32, section, 0) != 4) return error.Unsupported;
    return section[4..];
}

/// How many types a `.debug$T` section has: the room `addTypes` needs in `map`.
pub fn countTypes(section: []const u8) Error!usize {
    var all: Records = .{ .bytes = try body(section) };
    var n: usize = 0;
    while (try all.next()) |_| n += 1;
    return n;
}

/// The longest record a file can hold, with room for padding.
pub const scratch_size = 0x1_0010;

/// Adds the types and ids of a `.debug$T` section. `map[i]` is the new index of the `i`th.
/// `scratch`: `scratch_size` bytes. After `error.NoSpace`, the caller grows the tables and calls
/// again: what is there already is found.
pub fn addTypes(type_table: *types.Table, id_table: *types.Table, section: []const u8, map: []u32, scratch: []u8) Error!usize {
    var all: Records = .{ .bytes = try body(section) };
    var n: usize = 0;
    while (try all.next()) |record| {
        if (n == map.len) return error.NoSpace;
        const kind = cv.get(u16, record, 2);
        var o: cv.Out = .init(scratch);
        try o.bytes(record);
        // Indices only point back.
        var r: Remap = .{ .record = o.written(), .map = map[0..n] };
        try cv.typeIndices(record, &r);
        if (r.bad) return error.Invalid;
        try cv.padType(&o, 0);
        if (o.n > cv.max_record) return error.TooLong;
        cv.put(u16, o.buf, 0, @intCast(o.n - 2));
        map[n] = try (if (cv.LF.isId(kind)) id_table else type_table).add(o.written());
        n += 1;
    }
    return n;
}

pub const Object = struct {
    ids: *const types.Table,
    names: *names.Names,
    /// What `addTypes` said.
    map: []const u32,
    /// The number of the module it becomes.
    module: u16,
    /// Twice the bytes of all its `.debug$S` sections are enough for each of these.
    symbols: cv.Out,
    globals: *cv.Out,
    lines: cv.Out,
    /// Room for one number per 8 bytes of the checksums.
    files: []u32,
    num_files: usize = 0,

    strings: []const u8 = &.{},
    has_checksums: bool = false,

    const Sub = struct { kind: u32, bytes: []const u8 };
    const Subs = struct {
        bytes: []const u8,
        n: usize = 0,

        fn next(s: *Subs) error{Invalid}!?Sub {
            const left = s.bytes[@min(s.n, s.bytes.len)..];
            if (left.len < 8) return null;
            const len: usize = cv.get(u32, left, 4);
            if (len > left.len - 8) return error.Invalid;
            s.n += 8 + ((len + 3) & ~@as(usize, 3));
            return .{ .kind = cv.get(u32, left, 0), .bytes = left[8..][0..len] };
        }
    };

    /// Finds the paths, which any of the sections may have.
    pub fn scan(x: *Object, section: []const u8) Error!void {
        var all: Subs = .{ .bytes = try body(section) };
        while (try all.next()) |sub| {
            if (sub.kind != cv.Sub.strings) continue;
            if (x.strings.len != 0) return error.Unsupported;
            x.strings = sub.bytes;
        }
    }

    pub fn add(x: *Object, section: []const u8) Error!void {
        var all: Subs = .{ .bytes = try body(section) };
        while (try all.next()) |sub| switch (sub.kind) {
            cv.Sub.symbols => try x.addSymbols(sub.bytes),
            cv.Sub.lines => {
                if (sub.bytes.len < 12) return error.Invalid;
                if (cv.get(u16, sub.bytes, 4) == 0) continue;
                const s = try cv.beginSub(&x.lines, sub.kind);
                try x.lines.bytes(sub.bytes);
                try cv.endSub(&x.lines, s);
            },
            cv.Sub.checksums => try x.addChecksums(sub.bytes),
            cv.Sub.inlinee_lines => try x.addInlinees(sub.bytes),
            else => {},
        };
    }

    fn addSymbols(x: *Object, bytes: []const u8) Error!void {
        var all: Records = .{ .bytes = bytes };
        var depth: usize = 0;
        // Inside a function that is not in the image: how many scopes are open.
        var dropping: usize = 0;
        while (try all.next()) |record| {
            const kind = cv.get(u16, record, 2);
            const opens = cv.S.opens(kind);
            const closes = cv.S.closes(kind);
            if (dropping > 0) {
                if (opens) dropping += 1;
                if (closes) dropping -= 1;
                continue;
            }
            if (cv.S.isProc(kind)) {
                if (record.len < 40) return error.Invalid;
                if (cv.get(u16, record, cv.Proc.segment_at) == 0) {
                    dropping = 1;
                    continue;
                }
            }
            const global = switch (kind) {
                cv.S.gdata32, cv.S.gthread32 => true,
                cv.S.ldata32, cv.S.lthread32, cv.S.udt, cv.S.constant => depth == 0,
                else => false,
            };
            switch (kind) {
                cv.S.gdata32, cv.S.gthread32, cv.S.ldata32, cv.S.lthread32 => {
                    if (record.len < 15) return error.Invalid;
                    if (cv.get(u16, record, cv.data_segment_at) == 0) continue;
                },
                else => {},
            }

            const o = if (global) x.globals else &x.symbols;
            const at = o.n;
            try o.bytes(record);
            var r: Remap = .{ .record = o.buf[at..o.n], .map = x.map };
            if (!try cv.symbolIndices(record, &r)) {
                o.n = at;
                continue;
            }
            if (r.bad) return error.Invalid;
            try o.zeros((4 - ((o.n - at) % 4)) % 4);
            if (o.n - at > cv.max_record) return error.TooLong;
            o.patch(u16, at, @intCast(o.n - at - 2));

            switch (kind) {
                cv.S.gproc32_id, cv.S.lproc32_id, cv.S.lproc32_dpc_id => {
                    o.patch(u16, at + 2, switch (kind) {
                        cv.S.gproc32_id => cv.S.gproc32,
                        cv.S.lproc32_id => cv.S.lproc32,
                        else => cv.S.lproc32_dpc,
                    });
                    o.patch(u32, at + 28, x.typeOfId(cv.get(u32, o.buf, at + 28)));
                },
                cv.S.proc_id_end => o.patch(u16, at + 2, cv.S.end),
                else => {},
            }
            if (cv.S.isProc(kind)) {
                const name = std.mem.sliceTo(record[39..], 0);
                const is_global = kind == cv.S.gproc32 or kind == cv.S.gproc32_id;
                try cv.procref(x.globals, is_global, @intCast(root.module_symbols_at + at), x.module, name);
            }
            if (opens) depth += 1;
            if (closes) {
                if (depth == 0) return error.Invalid;
                depth -= 1;
            }
        }
        if (depth != 0 or dropping != 0) return error.Invalid;
    }
    fn typeOfId(x: *const Object, id: u32) u32 {
        const record = x.ids.get(id) orelse return 0;
        return switch (cv.get(u16, record, 2)) {
            cv.LF.func_id, cv.LF.mfunc_id => cv.get(u32, record, 8),
            else => 0,
        };
    }

    /// Lines name a file by the place of its entry, so entries keep their places and only the
    /// paths change.
    fn addChecksums(x: *Object, bytes: []const u8) Error!void {
        if (x.has_checksums) return error.Unsupported;
        x.has_checksums = true;
        const s = try cv.beginSub(&x.lines, cv.Sub.checksums);
        const at = x.lines.n;
        try x.lines.bytes(bytes);
        var n: usize = 0;
        while (n < bytes.len) {
            if (bytes.len - n < 6) return error.Invalid;
            const path_at = cv.get(u32, bytes, n);
            if (path_at >= x.strings.len) return error.Invalid;
            const name = try x.names.add(std.mem.sliceTo(x.strings[path_at..], 0));
            x.lines.patch(u32, at + n, name);
            if (x.num_files == x.files.len) return error.NoSpace;
            x.files[x.num_files] = name;
            x.num_files += 1;
            n += (6 + @as(usize, bytes[n + 4]) + 3) & ~@as(usize, 3);
        }
        try cv.endSub(&x.lines, s);
    }

    fn addInlinees(x: *Object, bytes: []const u8) Error!void {
        if (bytes.len < 4) return error.Invalid;
        const extra = switch (cv.get(u32, bytes, 0)) {
            0 => false,
            1 => true,
            else => return error.Unsupported,
        };
        const s = try cv.beginSub(&x.lines, cv.Sub.inlinee_lines);
        const at = x.lines.n;
        try x.lines.bytes(bytes);
        var r: Remap = .{ .record = x.lines.buf[at..x.lines.n], .map = x.map };
        var n: usize = 4;
        while (n < bytes.len) {
            if (bytes.len - n < 12) return error.Invalid;
            r.at(n);
            n += 12;
            if (extra) {
                if (bytes.len - n < 4) return error.Invalid;
                const more: usize = cv.get(u32, bytes, n);
                if (more > (bytes.len - n - 4) / 4) return error.Invalid;
                n += 4 + 4 * more;
            }
        }
        if (r.bad) return error.Invalid;
        try cv.endSub(&x.lines, s);
    }
};
