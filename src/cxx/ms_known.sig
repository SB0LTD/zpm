//! @zpm/cxx: how the functions that Visual C++ knows itself are declared. Its C calls them without a
//! header; ms_intrinsics.sig has their code.

const std = @import("std");
const base = @import("base.sig");
const types = @import("types.sig");
const unit = @import("unit.sig");
const decls = @import("decl.sig");
const parser = @import("parser.sig");

const none = base.none;
const Sym = base.Sym;
const Error = base.Error;
const Type = types.Type;
const Parser = parser.Parser;
const cut = std.mem.cutPrefix;
const eql = std.mem.eql;

/// Types as letters, the result first: `0` void, `c` char, `h` unsigned char, `s` and `t` short, `i` and
/// `I` int, `l` and `u` long, `q` and `w` 64 bits, each time without and with `unsigned`, `z` size_t.
/// In front of one: `*` a pointer to it, `~` volatile, `#` const.
const names = [_]struct { []const u8, []const u8 }{
    .{ "h*uu", "_BitScanForward _BitScanReverse" },
    .{ "h*uw", "_BitScanForward64 _BitScanReverse64" },
    .{ "h*~ll", "_interlockedbittestandset _interlockedbittestandreset" },
    .{ "h*~qq", "_interlockedbittestandset64 _interlockedbittestandreset64" },
    .{ "h*#ll", "_bittest" },
    .{ "h*#qq", "_bittest64" },
    .{ "h*ll", "_bittestandset _bittestandreset _bittestandcomplement" },
    .{ "h*qq", "_bittestandset64 _bittestandreset64 _bittestandcomplement64" },
    .{ "hhh", "_rotl8 _rotr8" },
    .{ "tth", "_rotl16 _rotr16" },
    .{ "IIi", "_rotl _rotr" },
    .{ "wwi", "_rotl64 _rotr64" },
    .{ "tt", "__popcnt16" },
    .{ "II", "__popcnt" },
    .{ "ww", "__popcnt64" },
    .{ "Iu", "_CountOneBits _CountLeadingZeros _CountTrailingZeros" },
    .{ "Iw", "_CountOneBits64 _CountLeadingZeros64 _CountTrailingZeros64" },
    .{ "qii", "__emul" },
    .{ "wII", "__emulu" },
    .{ "www*w", "_umul128" },
    .{ "qqq*q", "_mul128" },
    .{ "www", "__umulh" },
    .{ "qqq", "__mulh" },
    .{ "wwwh", "__shiftleft128 __shiftright128" },
    .{ "hu", "__readgsbyte __readfsbyte __readx18byte" },
    .{ "tu", "__readgsword __readfsword __readx18word" },
    .{ "uu", "__readgsdword __readfsdword __readx18dword" },
    .{ "wu", "__readgsqword __readx18qword" },
    .{ "0uh", "__writegsbyte __writefsbyte __writex18byte" },
    .{ "0ut", "__writegsword __writefsword __writex18word" },
    .{ "0uu", "__writegsdword __writefsdword __writex18dword" },
    .{ "0uw", "__writegsqword __writex18qword" },
    .{ "0", "_ReadWriteBarrier _ReadBarrier _WriteBarrier __faststorefence __debugbreak __nop __halt __int2c __ud2 __yield __wfe __wfi __sev __sevl" },
    .{ "0I", "__fastfail __dmb __dsb __isb" },
    .{ "*0", "_ReturnAddress _AddressOfReturnAddress" },
    .{ "*0z", "_alloca" },
    .{ "w", "__rdtsc" },
    .{ "0*ii", "__cpuid" },
    .{ "0*iii", "__cpuidex" },
    .{ "0*h*#hz", "__movsb" },
    .{ "0*t*#tz", "__movsw" },
    .{ "0*u*#uz", "__movsd" },
    .{ "0*w*#wz", "__movsq" },
    .{ "0*hhz", "__stosb" },
    .{ "0*ttz", "__stosw" },
    .{ "0*uuz", "__stosd" },
    .{ "0*wwz", "__stosq" },
    .{ "c*#~c", "__iso_volatile_load8" },
    .{ "s*#~s", "__iso_volatile_load16" },
    .{ "i*#~i", "__iso_volatile_load32" },
    .{ "q*#~q", "__iso_volatile_load64" },
    .{ "0*~cc", "__iso_volatile_store8" },
    .{ "0*~ss", "__iso_volatile_store16" },
    .{ "0*~ii", "__iso_volatile_store32" },
    .{ "0*~qq", "__iso_volatile_store64" },
    .{ "wi", "__getReg" },
    .{ "0*#0", "__prefetch" },
    .{ "qi", "_ReadStatusReg" },
    .{ "0iq", "_WriteStatusReg" },
};

/// The letters for `name`; null when it is none of these.
fn letters(name: []const u8, buf: *[24]u8) ?[]const u8 {
    if (cut(u8, name, "_Interlocked")) |rest| return interlocked(rest, buf);
    var short = name;
    // The variants of ARM64.
    if (cut(u8, name, "_interlockedbittestand") != null) for ([_][]const u8{ "_acq", "_rel", "_nf" }) |x| {
        if (std.mem.endsWith(u8, name, x)) short = name[0 .. name.len - x.len];
    };
    for (names) |x| {
        var words = std.mem.tokenizeScalar(u8, x[1], ' ');
        while (words.next()) |w| if (eql(u8, w, short)) return x[0];
    }
    return null;
}
/// What is done, and the width: nothing for a `long`.
fn interlocked(rest_: []const u8, buf: *[24]u8) ?[]const u8 {
    var rest = rest_;
    for ([_][]const u8{ "_acq", "_rel", "_nf", "_HLEAcquire", "_HLERelease", "_np" }) |x| if (std.mem.endsWith(u8, rest, x)) {
        rest = rest[0 .. rest.len - x.len];
        break;
    };
    const Name = struct { []const u8, usize };
    const width: []const u8, const values: usize = for ([_]Name{
        .{ "ExchangeAdd", 1 }, .{ "CompareExchange", 2 }, .{ "Exchange", 1 }, .{ "Increment", 0 }, .{ "Decrement", 0 },
        .{ "Add", 1 },         .{ "And", 1 },             .{ "Or", 1 },       .{ "Xor", 1 },
    }) |x| {
        if (cut(u8, rest, x[0])) |w| break .{ w, x[1] };
    } else return null;
    if (eql(u8, width, "128")) return if (values == 2) "h*~qqq*q" else null;
    const Width = struct { []const u8, []const u8 };
    const one = for ([_]Width{ .{ "", "l" }, .{ "8", "c" }, .{ "16", "s" }, .{ "64", "q" }, .{ "Pointer", "*0" } }) |x| {
        if (eql(u8, width, x[0])) break x[1];
    } else return null;
    var w: std.Io.Writer = .fixed(buf);
    w.print("{s}*~{s}", .{ one, one }) catch return null;
    for (0..values) |_| w.writeAll(one) catch return null;
    return w.buffered();
}

/// The type at the front of `text`, which loses its letters.
fn read(p: *Parser, text: *[]const u8) Error!Type {
    const t = &p.u.types;
    const c = text.*[0];
    text.* = text.*[1..];
    return switch (c) {
        '*' => try t.pointer(try read(p, text)),
        '~' => try t.withCv(try read(p, text), false, true),
        '#' => try t.withCv(try read(p, text), true, false),
        'z' => t.sizeType(),
        else => Type.basic(switch (c) {
            '0' => .void,
            'c' => .char,
            'h' => .uchar,
            's' => .short,
            't' => .ushort,
            'i' => .int,
            'I' => .uint,
            'l' => .long,
            'u' => .ulong,
            'q' => .llong,
            else => .ullong,
        }),
    };
}

/// The function `name`, which nobody declared, for a call with `count` arguments; null: it is none that
/// the compiler knows.
pub fn declared(p: *Parser, name: Sym, count: usize, where: u32) Error!?u32 {
    const u = p.u;
    if (!u.options.c or !u.target.msvc()) return null;
    var buf: [24]u8 = undefined;
    var text = letters(u.text(name), &buf) orelse return null;
    const result = try read(p, &text);
    var params: [8]Type = undefined;
    var n: usize = 0;
    while (text.len != 0) : (n += 1) params[n] = try read(p, &text);
    if (n != count) return p.failAt(where, "'{s}' has another number of arguments", name);
    const global = unit.Unit.global;
    const f = try u.newFunction(.{
        .kind = .function,
        .name = name,
        .loc = where,
        .scope = global,
        .ty = try u.types.func(result, params[0..n], .{}),
        .flags = .{ .c_linkage = true },
    }, .{});
    try decls.adoptParameters(p, f, .{ .params = try u.makeList(&.{}), .scope = try u.newScope(.params, global, none) }, false);
    return f;
}

test "letters of functions" {
    var buf: [24]u8 = undefined;
    for ([_][2][]const u8{
        .{ "_InterlockedIncrement", "l*~l" },        .{ "_InterlockedCompareExchange64_acq", "q*~qqq" },
        .{ "_InterlockedExchangePointer", "*0*~*0*0" }, .{ "_InterlockedCompareExchange128", "h*~qqq*q" },
        .{ "_BitScanReverse64", "h*uw" },            .{ "_interlockedbittestandset_nf", "h*~ll" },
    }) |x| try std.testing.expectEqualStrings(x[1], letters(x[0], &buf).?);
    for ([_][]const u8{ "_InterlockedNothing", "_BitScan", "printf", "" }) |x| try std.testing.expect(letters(x, &buf) == null);
}
