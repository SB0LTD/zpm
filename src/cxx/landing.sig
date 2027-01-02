//! @zpm/cxx: what the personality function of the C++ library reads about one function (the
//! language-specific data area of the Itanium ABI), as assembly text. The backend writes the code,
//! with a label before and behind each guarded call; it calls `head` for the lines behind the
//! function's `.cfi_startproc` or `.seh_proc`, and `write` when the code is there.
//!
//! The table of calls says for a range of code where an exception goes and which action it looks
//! at; an action is a list of filters, and a filter counts back in the table of types. The unwinder
//! asks with the address of a call: where no range has it, the program ends. So a function that
//! may throw has ranges for everything in between, and one that must not has none.
//!
//! Types are named so that the code needs no change when it is loaded: by a word near by that has
//! the address (ELF), by the entry in the global offset table (Mach-O). On Windows the table has
//! the address itself, and follows the unwind information in `.xdata`. On ARM (EHABI) it follows
//! `.handlerdata`, and the linker decides how a word names a type (R_ARM_TARGET2).

const std = @import("std");
const lower = @import("lower.sig");
const ms_eh = @import("ms_eh.sig");

const Error = lower.Error;
const Lower = lower.Lower;

/// 32-bit Windows: what it has for exceptions is no table, so the tables are those of Linux.
fn isPlainCoff(l: *const Lower) bool {
    return l.m.format == .coff and l.m.arch == .x86;
}
/// 32-bit Visual C++: the function is in the list of Windows while it runs.
pub fn inList(l: *const Lower) bool {
    return l.m.arch == .x86 and byFrame(l);
}

/// Whether the function in `l` needs any of this.
pub fn isNeeded(l: *const Lower) bool {
    // Nobody but the code itself asks: `writeActions`.
    if (l.m.arch.isWasm()) return false;
    return l.guards != 0 or l.strict;
}

/// Whether the slots of the function must be found from the frame pointer: ms_eh.sig.
pub fn byFrame(l: *const Lower) bool {
    return l.u.target.msvc() and isNeeded(l);
}

/// A name for the table of one function; it lives as long as the function.
pub fn labelFor(l: *Lower) Error![]const u8 {
    l.m.number += 1;
    return l.format("{s}exception{d}", .{ if (l.m.format == .macho) "L" else ".L", l.m.number });
}

/// The lines that tell the unwinder of the personality function and of the table `label`.
pub fn head(l: *Lower, label: []const u8) Error![]const u8 {
    return switch (l.m.format) {
        // ARM's own tables: the backend says so where the function ends.
        .elf => if (l.m.arch.isArm()) "" else l.format("\t.cfi_personality 155, {s}\n\t.cfi_lsda 27, {s}\n", .{ try l.m.wordFor("__gxx_personality_v0"), label }),
        // That of Objective-C leaves the handlers of C++ to the other.
        .macho => l.format("\t.cfi_personality 155, {s}\n\t.cfi_lsda 16, {s}\n", .{ if (l.u.options.objc) "___objc_personality_v0" else "___gxx_personality_v0", label }),
        .coff => if (inList(l)) "" else if (isPlainCoff(l)) l.format("\t.cfi_personality 0, ___gxx_personality_v0\n\t.cfi_lsda 0, {s}\n", .{label}) else if (l.u.target.msvc()) "\t.seh_handler " ++ ms_eh.personality ++ ", @unwind, @except\n" else "\t.seh_handler __gxx_personality_seh0, @unwind, @except\n",
    };
}

/// The table. `calls`: action and landing pad of each guarded call, in the order of the code.
/// `number` is in the names of the labels: `GB<number>_<call>` before a call, `GE...` behind it,
/// `BB<number>_<block>` of blocks. `first` and `end` are around the function.
pub fn write(l: *Lower, label: []const u8, calls: []const [2]u32, number: u32, first: []const u8, end: []const u8) Error!void {
    const m = l.m;
    const work = m.work.pos;
    defer m.work.pos = work;
    try enterSection(l);
    if (m.format == .macho) try m.print("GCC_except_table_{s}:\n", .{label});
    try m.print("{s}:\n\t.byte 255\n", .{label});
    const filters = m.filters.slice();
    if (filters.len == 0) {
        try m.print("\t.byte 255\n", .{});
    } else {
        try m.print("\t.byte {d}\n\t.uleb128 {s}t-{s}s\n{s}s:\n", .{ @as(u32, if (m.format == .coff or m.arch.isArm()) 0 else 155), label, label, label });
    }

    // Where the records of each action begin, counted from 1.
    const places = try m.work.take(u32, m.actions.len);
    var at: u32 = 1;
    for (m.actions.slice(), places) |x, *p| {
        p.* = if (x.n == 0) 0 else at;
        if (x.n == 0) continue;
        for (m.chain.items[x.first..][0..x.n]) |f| at += slebSize(f) + 1;
        if (x.cleanup) at += 2;
    }

    const local: []const u8 = if (m.format == .macho) "L" else ".L";
    try m.print("\t.byte 1\n\t.uleb128 {s}d-{s}c\n{s}c:\n", .{ label, label, label });
    for (calls, 0..) |c, k| {
        if (!l.quiet) {
            // What stands before it goes on in the caller.
            if (k == 0) {
                try m.print("\t.uleb128 0\n\t.uleb128 {s}GB{d}_0-{s}\n", .{ local, number, first });
            } else try m.print("\t.uleb128 {s}GE{d}_{d}-{s}\n\t.uleb128 {s}GB{d}_{d}-{s}GE{d}_{d}\n", .{ local, number, k - 1, first, local, number, k, local, number, k - 1 });
            try m.print("\t.byte 0\n\t.byte 0\n", .{});
        }
        if (c[0] >= places.len) return error.Unsupported;
        try m.print("\t.uleb128 {s}GB{d}_{d}-{s}\n", .{ local, number, k, first });
        try m.print("\t.uleb128 {s}GE{d}_{d}-{s}GB{d}_{d}\n", .{ local, number, k, local, number, k });
        try m.print("\t.uleb128 {s}BB{d}_{d}-{s}\n\t.uleb128 {d}\n", .{ local, number, c[1], first, places[c[0]] });
    }
    if (!l.quiet) {
        if (calls.len == 0) {
            try m.print("\t.uleb128 0\n\t.uleb128 {s}-{s}\n", .{ end, first });
        } else try m.print("\t.uleb128 {s}GE{d}_{d}-{s}\n\t.uleb128 {s}-{s}GE{d}_{d}\n", .{ local, number, calls.len - 1, first, end, local, number, calls.len - 1 });
        try m.print("\t.byte 0\n\t.byte 0\n", .{});
    }
    try m.print("{s}d:\n", .{label});

    try writeRecords(l);

    if (filters.len == 0) return;
    try m.alignTo(if (m.format == .coff and !isPlainCoff(l)) 8 else 4);
    var k = filters.len;
    while (k > 0) {
        k -= 1;
        const link = filters[k].link;
        const all = link.len == 0;
        switch (m.format) {
            .elf => if (all) {
                try m.print("\t.long 0\n", .{});
            } else if (m.arch.isArm()) {
                try m.print("\t.long {s}(TARGET2)\n", .{try m.quoted(link)});
            } else try m.print("\t.long {s}-.\n", .{try m.wordFor(link)}),
            .macho => if (all) {
                try m.print("\t.long 0\n", .{});
            } else if (m.arch == .x86_64) {
                try m.print("\t.long {s}@GOTPCREL+4\n", .{try m.quoted(link)});
            } else try m.print("{s}_{d}y:\n\t.long {s}@GOT-{s}_{d}y\n", .{ label, k, try m.quoted(link), label, k }),
            .coff => {
                const word: []const u8 = if (isPlainCoff(l)) "long" else "quad";
                if (all) try m.print("\t.{s} 0\n", .{word}) else try m.print("\t.{s} {s}\n", .{ word, try m.quoted(link) });
            },
        }
    }
    try m.print("{s}t:\n", .{label});
}

/// The filters of each action.
fn writeRecords(l: *Lower) Error!void {
    const m = l.m;
    for (m.actions.slice()) |x| {
        if (x.n == 0) continue;
        const list = m.chain.items[x.first..][0..x.n];
        for (list, 0..) |f, k| {
            // The next record follows, or there is none.
            const more = k + 1 < list.len or x.cleanup;
            try m.print("\t.sleb128 {d}\n\t.byte {d}\n", .{ f, @intFromBool(more) });
        }
        if (x.cleanup) try m.print("\t.byte 0\n\t.byte 0\n", .{});
    }
}

/// The table on WebAssembly: there are no addresses in it, the landing pads say themselves which
/// action is theirs. So it has an entry for every action, in place of those for calls.
pub fn writeActions(l: *Lower) Error!void {
    const m = l.m;
    const name = l.exception_table;
    if (name.len == 0) return;
    const work = m.work.pos;
    defer m.work.pos = work;
    const filters = m.filters.slice();
    const places = try m.work.take(u32, m.actions.len);
    // Bytes of the entries, and of the records so far.
    var calls: u32 = 0;
    var records: u32 = 0;
    for (m.actions.slice(), places, 0..) |x, *p, k| {
        p.* = if (x.n == 0) 0 else records + 1;
        calls += ulebSize(@intCast(k)) + ulebSize(p.*);
        if (x.n == 0) continue;
        for (m.chain.items[x.first..][0..x.n]) |f| records += slebSize(f) + 1;
        if (x.cleanup) records += 2;
    }
    // The distance to the end of the types always takes three bytes: the space in front of them
    // depends on it.
    const front = 1 + ulebSize(calls) + calls + records;
    const space = (4 - (5 + front) % 4) % 4;
    const far = front + space + 4 * filters.len;
    if (far >= 1 << 21) return error.Unsupported;
    try enterSection(l);
    try m.print("\t.type {s},@object\n\t.size {s}, {d}\n{s}:\n\t.byte 255\n\t.byte 0\n", .{ name, name, 5 + far, name });
    try m.print("\t.byte {d}\n\t.byte {d}\n\t.byte {d}\n", .{ (far & 127) | 128, ((far >> 7) & 127) | 128, far >> 14 });
    try m.print("\t.byte 1\n\t.uleb128 {d}\n", .{calls});
    for (places, 0..) |p, k| try m.print("\t.uleb128 {d}\n\t.uleb128 {d}\n", .{ k, p });
    try writeRecords(l);
    if (space != 0) try m.print("\t.zero {d}\n", .{space});
    var k = filters.len;
    while (k > 0) {
        k -= 1;
        if (filters[k].link.len == 0) try m.print("\t.long 0\n", .{}) else try m.print("\t.long {s}\n", .{try m.quoted(filters[k].link)});
    }
}

fn enterSection(l: *Lower) Error!void {
    const m = l.m;
    switch (m.format) {
        .elf => {
            // `.handlerdata` is the section already.
            if (m.arch.isArm()) return m.alignTo(4);
            const g = m.now orelse return error.Unsupported;
            // All data is in one memory there, and so is this.
            const of: []const u8 = if (m.arch.isWasm()) ".rodata.gcc_except_table" else ".gcc_except_table";
            const name = if (g.selectany or m.o.function_sections) try m.quoted(try l.format("{s}.{s}", .{ of, g.link })) else of;
            if (g.selectany) {
                // It goes when the function goes.
                try m.print("\t.section {s},\"aG\",{c}progbits,{s},comdat\n", .{ name, m.sigil(), try m.quoted(g.link) });
            } else try m.print("\t.section {s},\"a\",{c}progbits\n", .{ name, m.sigil() });
            try m.alignTo(4);
        },
        .macho => {
            try m.print("\t.section __TEXT,__gcc_except_tab\n", .{});
            try m.alignTo(4);
        },
        // The assembler is in .xdata.
        .coff => if (isPlainCoff(l)) {
            const g = m.now orelse return error.Unsupported;
            if (g.selectany or (m.o.function_sections and g.section == null)) {
                // It goes when the function goes.
                try m.print("\t.section {s},\"dr\",associative,{s}\n", .{ try m.quoted(try l.format(".gcc_except_table${s}", .{g.link})), try m.quoted(g.link) });
            } else try m.print("\t.section .gcc_except_table,\"dr\"\n", .{});
            try m.alignTo(4);
        },
    }
}

fn ulebSize(v: u32) u32 {
    var n: u32 = 1;
    var x = v;
    while (x > 127) : (x >>= 7) n += 1;
    return n;
}
fn slebSize(v: u32) u32 {
    var n: u32 = 1;
    var x = v;
    while (x > 63) : (x >>= 7) n += 1;
    return n;
}

test "sizes of filters" {
    try std.testing.expectEqual(1, slebSize(1));
    try std.testing.expectEqual(1, slebSize(63));
    try std.testing.expectEqual(2, slebSize(64));
    try std.testing.expectEqual(2, slebSize(8191));
    try std.testing.expectEqual(3, slebSize(8192));
    try std.testing.expectEqual(1, ulebSize(127));
    try std.testing.expectEqual(2, ulebSize(128));
}
