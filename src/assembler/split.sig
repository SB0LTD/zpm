//! `-gsplit-dwarf`: what the assembler made from one text becomes two objects. The sections whose
//! names end in `.dwo` go to a file of their own, which only debuggers read; the rest is for the
//! linker. ELF only.

const std = @import("std");
const types = @import("types.sig");
const Output = types.Output;
const none = types.none;

pub const Part = enum {
    /// Everything but the sections of `dwo`.
    object,
    dwo,
};

/// `part` of `out`; points into `out` and `arena`. `Unsupported`: something of one part names a place
/// in the other one, or the linker would have to fill in something of `dwo`.
pub fn take(out: *const Output, part: Part, arena: *types.Arena) types.Error!Output {
    const numbers = try arena.alloc(u32, out.sections.len);
    var n: u32 = 0;
    for (out.sections, numbers) |*s, *to| {
        const inside = std.mem.endsWith(u8, s.name, ".dwo");
        if (inside and s.reloc_count != 0) return error.Unsupported;
        to.* = none;
        if (inside != (part == .dwo)) continue;
        to.* = n;
        n += 1;
    }
    const sections = try arena.alloc(types.Section, n);
    for (out.sections, numbers) |*s, to| {
        if (to == none) continue;
        const t = &sections[to];
        t.* = s.*;
        if (s.link) |i| {
            if (i >= numbers.len or numbers[i] == none) return error.Unsupported;
            t.link = numbers[i];
        }
        if (part == .dwo) {
            t.first_reloc = 0;
            // Nobody links this file: nothing has to say that a linker leaves them out.
            t.flags &= ~@as(u64, 0x8000_0000);
        }
    }
    var r = out.*;
    r.sections = sections;
    // Entries name each other by their distance, so the other file needs no symbols.
    if (part == .dwo) {
        r.symbols = &.{};
        r.relocs = &.{};
        r.file = "";
        return r;
    }
    const symbols = try arena.alloc(types.Symbol, out.symbols.len);
    for (out.symbols, symbols) |*s, *to| {
        to.* = s.*;
        if (s.place != .section) continue;
        if (s.section >= numbers.len) return error.Invalid;
        to.section = numbers[s.section];
        if (to.section != none) continue;
        // Its number has to stay, for the relocations.
        if (!s.temporary) return error.Unsupported;
        to.place = .absolute;
        to.value = 0;
    }
    const relocs = try arena.alloc(types.Reloc, out.relocs.len);
    for (out.relocs, relocs) |*s, *to| {
        to.* = s.*;
        if (s.section >= numbers.len) return error.Invalid;
        to.section = numbers[s.section];
        const symbol = switch (s.target) {
            .none => null,
            .symbol => |i| i,
            .section => |i| {
                if (i >= numbers.len or numbers[i] == none) return error.Unsupported;
                to.target = .{ .section = numbers[i] };
                continue;
            },
        };
        for ([_]?u32{ symbol, s.minus }) |k| {
            const i = k orelse continue;
            if (i >= symbols.len) return error.Invalid;
            if (symbols[i].place == .absolute and out.symbols[i].place == .section) return error.Unsupported;
        }
    }
    r.symbols = symbols;
    r.relocs = relocs;
    return r;
}

test take {
    const root = @import("assembler.sig");
    const target: types.Target = .{ .arch = .x86_64, .format = .elf };
    const source =
        \\    .text
        \\f:  call g
        \\.Lend:
        \\    .section .debug_info.dwo,"e",@progbits
        \\.Lunit:
        \\    .long .Lentry-.Lunit
        \\.Lentry:
        \\    .long .Lend-f
        \\    .section .debug_addr,"",@progbits
        \\    .quad f
        \\
    ;
    const Room = struct {
        var mem: [1 << 20]u8 align(16) = undefined;
        var more: [1 << 14]u8 align(16) = undefined;
        var file: [1 << 14]u8 = undefined;
    };
    var diag: types.Diag = .{};
    const out = try root.assemble(source, .{ .target = target }, &Room.mem, &diag);
    var arena: types.Arena = .{ .buf = &Room.more };
    const object = try take(&out, .object, &arena);
    for (object.sections) |*s| try std.testing.expect(!std.mem.endsWith(u8, s.name, ".dwo"));
    try std.testing.expectEqual(out.relocs.len, object.relocs.len);
    for (object.relocs) |*r| try std.testing.expect(r.section < object.sections.len);
    const first = try root.object.write(&object, target, &Room.file);
    try std.testing.expect(std.mem.indexOf(u8, first, ".dwo") == null);

    const dwo = try take(&out, .dwo, &arena);
    try std.testing.expectEqual(1, dwo.sections.len);
    try std.testing.expectEqualSlices(u8, &.{ 4, 0, 0, 0, 5, 0, 0, 0 }, dwo.sections[0].bytes);
    try std.testing.expectEqual(0, dwo.sections[0].flags);
    const second = try root.object.write(&dwo, target, &Room.file);
    try std.testing.expect(std.mem.indexOf(u8, second, ".debug_info.dwo") != null);

    // An address in the part that is not linked.
    const wrong = try root.assemble(source ++ "\n .section .debug_ranges.dwo,\"e\",@progbits\n .quad f\n", .{ .target = target }, &Room.mem, &diag);
    try std.testing.expectError(error.Unsupported, take(&wrong, .object, &arena));
}
