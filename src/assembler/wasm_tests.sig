//! Tests of WebAssembly: known encodings, a whole object byte by byte, what a larger one has where,
//! and what is refused.

const std = @import("std");
const types = @import("types.sig");
const root = @import("assembler.sig");

const testing = std.testing;
const Target = types.Target;

const wasm32: Target = .{ .arch = .wasm32, .format = .elf };
const wasm64: Target = .{ .arch = .wasm64, .format = .elf };

const Room = struct {
    var mem: [4 << 20]u8 align(16) = undefined;
    var file: [1 << 16]u8 = undefined;
};

fn run(source: []const u8, target: Target) !types.Output {
    var diag: types.Diag = .{};
    return root.assemble(source, .{ .target = target }, &Room.mem, &diag) catch |err| {
        std.debug.print("line {d}: {s}\n", .{ diag.line, diag.message() });
        return err;
    };
}
fn object(source: []const u8, target: Target) ![]const u8 {
    const out = try run(source, target);
    return root.object.write(&out, target, &Room.file);
}

/// One instruction in a function without locals.
fn expectCode(want: []const u8, instruction: []const u8, target: Target) !void {
    var buf: [512]u8 = undefined;
    const t = try std.fmt.bufPrint(&buf, "f:\n.functype f () -> ()\n{s}\nend_function\n", .{instruction});
    const out = try run(t, target);
    const got = out.sections[0].bytes;
    testing.expectEqualSlices(u8, want, got[1 .. got.len - 1]) catch |err| {
        std.debug.print("{s}\n", .{instruction});
        return err;
    };
}

test "WebAssembly: instructions" {
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "i32.const -1", &.{ 0x41, 0x7f } },
        .{ "i32.const 0xffffffff", &.{ 0x41, 0x7f } },
        .{ "i32.const 64", &.{ 0x41, 0xc0, 0x00 } },
        .{ "i64.const 624485", &.{ 0x42, 0xe5, 0x8e, 0x26 } },
        .{ "f32.const 0x1.8p1", &.{ 0x43, 0, 0, 0x40, 0x40 } },
        .{ "f64.const -1.0", &.{ 0x44, 0, 0, 0, 0, 0, 0, 0xf0, 0xbf } },
        .{ "f32.const -infinity", &.{ 0x43, 0, 0, 0x80, 0xff } },
        .{ "f64.const nan", &.{ 0x44, 0, 0, 0, 0, 0, 0, 0xf8, 0x7f } },
        .{ "f32.const nan:0x200001", &.{ 0x43, 1, 0, 0xa0, 0x7f } },
        .{ "local.get 200", &.{ 0x20, 0xc8, 0x01 } },
        .{ "i32.load 0", &.{ 0x28, 2, 0 } },
        .{ "i64.load32_u 200:p2align=0", &.{ 0x35, 0, 0xc8, 0x01 } },
        .{ "i64.store 8", &.{ 0x37, 3, 8 } },
        .{ "v128.load 0", &.{ 0xfd, 0, 4, 0 } },
        .{ "v128.load16_splat 2", &.{ 0xfd, 8, 1, 2 } },
        .{ "v128.store8_lane 0:p2align=0, 15", &.{ 0xfd, 0x58, 0, 0, 15 } },
        .{ "i32.atomic.rmw16.cmpxchg_u 0", &.{ 0xfe, 0x4b, 1, 0 } },
        .{ "memory.atomic.notify 0", &.{ 0xfe, 0, 2, 0 } },
        .{ "atomic.fence", &.{ 0xfe, 3, 0 } },
        .{ "memory.copy 0, 0", &.{ 0xfc, 10, 0, 0 } },
        .{ "memory.fill 0", &.{ 0xfc, 11, 0 } },
        .{ "memory.size 0", &.{ 0x3f, 0 } },
        .{ "memory.grow", &.{ 0x40, 0 } },
        .{ "f64.select", &.{0x1b} },
        .{ "select v128", &.{ 0x1c, 1, 0x7b } },
        .{ "block i32; end_block", &.{ 0x02, 0x7f, 0x0b } },
        .{ "loop; block; br_table {0, 1, 2}; end_block; end_loop", &.{ 3, 0x40, 2, 0x40, 0x0e, 2, 0, 1, 2, 0x0b, 0x0b } },
        .{ "block (i32) -> (i32); end", &.{ 0x02, 0x80, 0x80, 0x80, 0x80, 0, 0x0b } },
        .{ "i32x4.mul", &.{ 0xfd, 0xb5, 0x01 } },
        .{ "f64x2.extract_lane 1", &.{ 0xfd, 0x21, 1 } },
        .{ "v128.const 1, -1", &.{ 0xfd, 12, 1, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff } },
        .{ "i64.extend32_s # with a comment", &.{0xc4} },
        .{ "call f", &.{ 0x10, 0x80, 0x80, 0x80, 0x80, 0 } },
        .{ "call_indirect (i32) -> ()", &.{ 0x11, 0x80, 0x80, 0x80, 0x80, 0, 0 } },
        // A distance that is known only at the end.
        .{ "i32.const b-a\n.data\na: .long 5\nb: .text", &.{ 0x41, 0x84, 0x80, 0x80, 0x80, 0 } },
    }) |c| try expectCode(c[1], c[0], wasm32);
    try expectCode(&.{ 0x42, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0 }, "i64.const x", wasm64);
}

test "WebAssembly: locals" {
    const out = try run("f:\n.functype f (i32) -> ()\n.local i32, i32\n.local i32, f64\nlocal.get 3\ndrop\nend_function\n", wasm32);
    try testing.expectEqualSlices(u8, &.{ 2, 3, 0x7f, 1, 0x7c, 0x20, 3, 0x1a, 0x0b }, out.sections[0].bytes);
}

test "WebAssembly: an object" {
    const got = try object(
        \\    .functype g () -> ()
        \\    .globl f
        \\    .type f, @function
        \\f:
        \\    .functype f () -> (i32)
        \\    call g
        \\    i32.const x
        \\    i32.load 0
        \\    end_function
        \\    .section .data.x,"aw",@progbits
        \\    .p2align 2
        \\    .type x, @object
        \\    .size x, 4
        \\x:
        \\    .long 7
    , wasm32);
    const want = "0061736d01000000018880808000026000006000017f02a0808080000203656e" ++
        "760f5f5f6c696e6561725f6d656d6f727902000103656e760167000003828080" ++
        "800001010a93808080000111001080808080004180808080002802000b0b8a80" ++
        "808000010041000b040700000000b080808000076c696e6b696e670208908080" ++
        "800003010201780000040010000000010166058b8080800001072e646174612e" ++
        "7802000094808080000a72656c6f632e434f44450302000401040a0000";
    var bytes: [want.len / 2]u8 = undefined;
    try testing.expectEqualSlices(u8, try std.fmt.hexToBytes(&bytes, want), got);
}

/// The sections of an object.
const Reader = struct {
    b: []const u8,
    i: usize = 8,

    fn uleb(r: *Reader) u32 {
        var v: u64 = 0;
        var s: u6 = 0;
        while (true) {
            const x = r.b[r.i];
            r.i += 1;
            v |= @as(u64, x & 127) << s;
            if (x < 128) return @intCast(v);
            s += 7;
        }
    }
    fn text(r: *Reader) []const u8 {
        const n = r.uleb();
        r.i += n;
        return r.b[r.i - n .. r.i];
    }
    /// The contents of a section; `name` for id 0, whose contents begin behind it.
    fn find(b: []const u8, id: u8, name: []const u8) ?[]const u8 {
        var r: Reader = .{ .b = b };
        while (r.i < b.len) {
            const x = b[r.i];
            r.i += 1;
            const n = r.uleb();
            const end = r.i + n;
            if (x == id) {
                if (id != 0) return b[r.i..end];
                if (std.mem.eql(u8, r.text(), name)) return b[r.i..end];
            }
            r.i = end;
        }
        return null;
    }
};

test "WebAssembly: tables, exports, constructors, groups, debug sections" {
    const got = try object(
        \\    .globaltype __stack_pointer, i32
        \\    .functype outside (i32, i64) -> (f64)
        \\    .import_module outside, "wasi"
        \\    .import_name outside, "in"
        \\    .weak maybe
        \\    .functype maybe () -> ()
        \\    .functype unused () -> ()
        \\    .section .text.start,"ax",@progbits
        \\    .globl start
        \\    .export_name start, "_start"
        \\start:
        \\    .functype start () -> ()
        \\    global.get __stack_pointer
        \\    drop
        \\    i32.const start
        \\    call_indirect () -> ()
        \\    i32.const maybe
        \\    drop
        \\    i32.const 1
        \\    i64.const 2
        \\    call outside
        \\    drop
        \\.Lmid:
        \\    i32.const .Ltext+1
        \\    drop
        \\    end_function
        \\.Lend:
        \\    .section .text.once,"axG",@progbits,once,comdat
        \\    .weak once
        \\    .hidden once
        \\once:
        \\    .functype once () -> ()
        \\    end_function
        \\    .set again, once
        \\    .globl again
        \\    .section .init_array.101,"aw",@init_array
        \\    .long once
        \\    .section .rodata.str1.1,"aMS",@progbits,1
        \\.Ltext: .asciz "x"
        \\    .section .data.p,"aw",@progbits
        \\    .long start
        \\    .long outside
        \\    .section .bss.b,"aw",@nobits
        \\    .globl b
        \\    .size b, 6
        \\b:  .skip 6
        \\    .section .debug_info,"",@progbits
        \\    .long start
        \\    .long .Lend-start
        \\    .long .Lmid
        \\    .long .debug_str+4
        \\    .section .debug_str,"MS",@progbits,1
        \\.debug_str:
        \\    .asciz "one two"
        \\    .section .sig_lto,"",@
        \\    .ascii "SLTO"
        \\    .section .custom_section.target_features,"",@
        \\    .int8 1
        \\    .int8 43
        \\    .int8 8
        \\    .ascii "sign-ext"
    , wasm32);
    const eq = testing.expectEqualSlices;
    // Two functions, a global, a table and the memory.
    const imports = Reader.find(got, 2, "").?;
    try testing.expectEqual(@as(u8, 5), imports[0]);
    try testing.expect(std.mem.indexOf(u8, imports, "\x04wasi\x02in\x00") != null);
    try testing.expect(std.mem.indexOf(u8, imports, "unused") == null);
    try eq(u8, "\x01\x06_start\x00\x02", Reader.find(got, 7, "").?);
    // start, maybe and outside have their addresses taken.
    try testing.expectEqual(@as(u8, 3), Reader.find(got, 9, "").?[5]);
    // Strings, data, zeros.
    const data = Reader.find(got, 11, "").?;
    try testing.expectEqual(@as(u8, 3), data[0]);
    try testing.expect(std.mem.endsWith(u8, data, "\x0b\x06\x00\x00\x00\x00\x00\x00"));
    // Not a part of the program.
    try eq(u8, "SLTO", Reader.find(got, 0, ".sig_lto").?);
    const link = Reader.find(got, 0, "linking").?;
    // The group: its function is the second of this file, behind two imported ones.
    try testing.expect(std.mem.endsWith(u8, link, "\x01\x04once\x00\x01\x01\x03"));
    // In the section for the debugger: two places in the function, a place in the other section.
    const debug = Reader.find(got, 0, "reloc..debug_info").?;
    try testing.expectEqual(@as(u8, 3), debug[1]);
    try eq(u8, &.{ 8, 0 }, debug[2..4]);
    try eq(u8, &.{ 8, 8 }, debug[6..8]);
    try eq(u8, &.{ 9, 12 }, debug[10..12]);
    // Last of all.
    try testing.expect(std.mem.endsWith(u8, got, "\x0ftarget_features\x01+\x08sign-ext"));
}

test "WebAssembly: refused" {
    for ([_][]const u8{
        "nop",
        "f: .functype f () -> ()\n nop",
        "f: .functype f () -> ()\n block\n end_function",
        "f: .functype f () -> ()\n br 1\n end_function",
        "f: .functype f () -> ()\n end_block\n end_function",
        "f: .functype f () -> ()\n call g\n end_function",
        "f: .functype f () -> ()\n global.get g\n end_function",
        "f: .functype f () -> ()\n i32.frob\n end_function",
        "f: .functype f () -> ()\n i32.load 0:p2align=3\n end_function",
        "f: .functype f () -> ()\n i64.const x\n end_function",
        "f: .functype f () -> ()\n nop\n .local i32\n end_function",
        "f: .functype f () -> ()\n i16x8.extract_lane_s 8\n end_function",
        "f: .functype f () -> ()\n end_function\n .functype f (i32) -> ()",
        "f: .functype f () -> ()\n g: .functype g () -> ()\n end_function",
        "f: .functype f () -> ()\n i32.const .Lx\n .Lx: end_function",
        "f: .functype f () -> ()\n end_function\n .data\n .short f",
        "f: .functype f (i33) -> ()\n end_function",
        ".byte 1",
        "f: .cfi_startproc",
    }) |x| {
        var diag: types.Diag = .{};
        if (root.assemble(x, .{ .target = wasm32 }, &Room.mem, &diag)) |_| {
            std.debug.print("not refused: {s}\n", .{x});
            return error.TestUnexpectedResult;
        } else |err| {
            try testing.expect(err != error.NoSpace);
            try testing.expect(diag.message().len > 0);
        }
    }
}
