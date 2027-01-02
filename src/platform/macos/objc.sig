//! Calls into macOS' Objective-C frameworks from Sig, with nothing linked:
//! the runtime and each framework are looked up when first needed, so the
//! program is built without Apple's SDK.
//!
//!     const NSString = objc.class("NSString");
//!     const s = objc.send(objc.Id, NSString, "stringWithUTF8String:", .{text});
//!
//! Wire it as the module `objc`: several modules use it, and a file may
//! belong to only one. Every thread that calls into AppKit or Foundation outside the event loop
//! needs a `Pool`. Sending to null does nothing and answers zero, as in
//! Objective-C. Nothing here allocates; what the frameworks make is theirs.

const std = @import("std");
const builtin = @import("builtin");

/// Writing and reading films with AVFoundation.
pub const film = @import("film.sig");

pub const Id = ?*anyopaque;
pub const Sel = *anyopaque;
/// BOOL: a signed char on Intel, a real bool on Apple's processors; one byte
/// that is 0 or 1 on both.
pub const Bool = u8;
pub const Size = extern struct { w: f64, h: f64 };
pub const Point = extern struct { x: f64, y: f64 };
pub const Rect = extern struct { x: f64, y: f64, w: f64, h: f64 };
pub const Range = extern struct { at: usize, len: usize };
/// Where a search found nothing, and a range that is none.
pub const not_found: usize = std.math.maxInt(isize);

extern "c" fn dlopen(path: [*:0]const u8, mode: c_int) ?*anyopaque;
extern "c" fn dlsym(handle: ?*anyopaque, name: [*:0]const u8) ?*anyopaque;
const RTLD_LAZY = 1;
const RTLD_DEFAULT: ?*anyopaque = @ptrFromInt(@as(usize, @bitCast(@as(isize, -2))));

/// Loads a framework by name ("AppKit"); again is free. False: this macOS
/// has none of that name.
pub fn framework(comptime name: []const u8) bool {
    const S = struct {
        // (named here, or all names would share one place)
        const of = name;
        var got = std.atomic.Value(u8).init(0);
    };
    const v = S.got.load(.acquire);
    if (v != 0) return v == 1;
    const ok = dlopen("/System/Library/Frameworks/" ++ name ++ ".framework/" ++ name, RTLD_LAZY) != null;
    S.got.store(if (ok) 1 else 2, .release);
    return ok;
}

/// A function or a constant's address out of a loaded framework or library.
pub fn symbol(comptime T: type, comptime name: [:0]const u8) ?T {
    const S = struct {
        // (named here, or all names would share one place)
        const of = name;
        var at = std.atomic.Value(usize).init(0);
    };
    var v = S.at.load(.acquire);
    if (v == 0) {
        v = @intFromPtr(dlsym(RTLD_DEFAULT, name) orelse return null);
        S.at.store(v, .release);
    }
    return @ptrFromInt(v);
}

/// A constant object of a framework ("NSPasteboardTypeString").
pub fn constant(comptime name: [:0]const u8) Id {
    const p = symbol(*const Id, name) orelse return null;
    return p.*;
}

fn runtime(comptime T: type, comptime name: [:0]const u8) T {
    const lib = struct {
        var open = std.atomic.Value(bool).init(false);
    };
    if (!lib.open.load(.acquire)) {
        _ = dlopen("/usr/lib/libobjc.A.dylib", RTLD_LAZY);
        lib.open.store(true, .release);
    }
    return symbol(T, name) orelse @panic("macOS' Objective-C runtime has no " ++ name);
}

/// A class, kept after the first look. Load its framework before.
pub fn class(comptime name: [:0]const u8) Id {
    const S = struct {
        // (named here, or all names would share one place)
        const of = name;
        var at = std.atomic.Value(usize).init(0);
    };
    const v = S.at.load(.acquire);
    if (v != 0) return @ptrFromInt(v);
    const c = runtime(*const fn ([*:0]const u8) callconv(.c) Id, "objc_getClass")(name);
    if (c) |p| S.at.store(@intFromPtr(p), .release);
    return c;
}

pub fn selector(comptime name: [:0]const u8) Sel {
    const S = struct {
        // (named here, or all names would share one place)
        const of = name;
        var at = std.atomic.Value(usize).init(0);
    };
    const v = S.at.load(.acquire);
    if (v != 0) return @ptrFromInt(v);
    const s = runtime(*const fn ([*:0]const u8) callconv(.c) Sel, "sel_registerName")(name);
    S.at.store(@intFromPtr(s), .release);
    return s;
}

/// Sends a message. The types of `args` are the ones the method declares:
/// cast numbers (`@as(usize, 1)`) and structs yourself.
pub fn send(comptime R: type, to: Id, comptime name: [:0]const u8, args: anytype) R {
    return sendFrom(R, to, name, args, null);
}

/// The same message as the class above `above` understands it: what `super`
/// is inside a method.
pub fn sendSuper(comptime R: type, to: Id, above: Id, comptime name: [:0]const u8, args: anytype) R {
    return sendFrom(R, to, name, args, above);
}

fn sendFrom(comptime R: type, to: Id, comptime name: [:0]const u8, args: anytype, above: Id) R {
    const A = @TypeOf(args);
    const n = @typeInfo(A).@"struct".field_types.len;
    // (a struct of more than 16 bytes comes back through memory, which on
    // Intel is another entry)
    const big = builtin.cpu.arch == .x86_64 and @typeInfo(R) == .@"struct" and @sizeOf(R) > 16;
    const how = if (big) "_stret" else "";
    var super = extern struct { to: Id, class: Id }{ .to = to, .class = above };
    const first: *anyopaque = if (above != null) @ptrCast(&super) else to orelse
        return if (R == void) {} else std.mem.zeroes(R);
    const sel = selector(name);
    const f = if (above != null) runtime(*const anyopaque, "objc_msgSendSuper" ++ how) else runtime(*const anyopaque, "objc_msgSend" ++ how);
    const S = *anyopaque;
    return switch (n) {
        0 => @as(*const fn (S, Sel) callconv(.c) R, @ptrCast(@alignCast(f)))(first, sel),
        1 => @as(*const fn (S, Sel, Arg(A, 0)) callconv(.c) R, @ptrCast(@alignCast(f)))(first, sel, args[0]),
        2 => @as(*const fn (S, Sel, Arg(A, 0), Arg(A, 1)) callconv(.c) R, @ptrCast(@alignCast(f)))(first, sel, args[0], args[1]),
        3 => @as(*const fn (S, Sel, Arg(A, 0), Arg(A, 1), Arg(A, 2)) callconv(.c) R, @ptrCast(@alignCast(f)))(first, sel, args[0], args[1], args[2]),
        4 => @as(*const fn (S, Sel, Arg(A, 0), Arg(A, 1), Arg(A, 2), Arg(A, 3)) callconv(.c) R, @ptrCast(@alignCast(f)))(first, sel, args[0], args[1], args[2], args[3]),
        5 => @as(*const fn (S, Sel, Arg(A, 0), Arg(A, 1), Arg(A, 2), Arg(A, 3), Arg(A, 4)) callconv(.c) R, @ptrCast(@alignCast(f)))(first, sel, args[0], args[1], args[2], args[3], args[4]),
        else => @compileError("no method here takes more than 5"),
    };
}

/// The message function itself, as the type of a method that takes more:
/// `entry(*const fn (*anyopaque, Sel, ...) callconv(.c) R)(to, selector, ...)`.
pub fn entry(comptime F: type) F {
    return runtime(F, "objc_msgSend");
}

/// What an argument is passed as: a null or a string literal needs a type.
fn Arg(comptime A: type, comptime i: usize) type {
    const F = @typeInfo(A).@"struct".field_types[i];
    if (F == @TypeOf(null)) return Id;
    if (F == comptime_int or F == comptime_float) @compileError("give the number the method's type");
    if (@typeInfo(F) == .pointer and @typeInfo(@typeInfo(F).pointer.child) == .array) return [*:0]const u8;
    return F;
}

/// Objects the frameworks made "autoreleased" are freed when it closes.
/// Open and close in the same scope, on the same thread.
pub const Pool = struct {
    token: ?*anyopaque,
    pub fn open() Pool {
        return .{ .token = runtime(*const fn () callconv(.c) ?*anyopaque, "objc_autoreleasePoolPush")() };
    }
    pub fn close(p: Pool) void {
        runtime(*const fn (?*anyopaque) callconv(.c) void, "objc_autoreleasePoolPop")(p.token);
    }
};

/// An autoreleased NSString of UTF-8 text; null when it is not UTF-8.
pub fn string(text: []const u8) Id {
    _ = framework("Foundation");
    const s = send(Id, class("NSString"), "alloc", .{});
    const made = send(Id, s, "initWithBytes:length:encoding:", .{ @as(?*const anyopaque, @ptrCast(text.ptr)), text.len, @as(usize, 4) });
    return send(Id, made, "autorelease", .{});
}

/// The UTF-8 of an NSString, in the caller's buffer; null when it does not
/// fit or there is no string.
pub fn utf8(s: Id, out: []u8) ?[]u8 {
    if (s == null) return null;
    const n = send(usize, s, "lengthOfBytesUsingEncoding:", .{@as(usize, 4)});
    if (n > out.len) return null;
    var used: usize = 0;
    const all = Range{ .at = 0, .len = send(usize, s, "length", .{}) };
    if (all.len == 0) return out[0..0];
    // (six arguments: one more than `send` takes)
    const F = *const fn (*anyopaque, Sel, [*]u8, usize, *usize, usize, usize, Range, ?*Range) callconv(.c) Bool;
    const f = runtime(F, "objc_msgSend");
    if (f(s.?, selector("getBytes:maxLength:usedLength:encoding:options:range:remainingRange:"), out.ptr, out.len, &used, 4, 0, all, null) == 0) return null;
    return if (used == n) out[0..used] else null;
}

/// Makes a class of our own. `add` its methods, then `register` it once.
pub const Maker = struct {
    class: Id,
    pub fn begin(comptime name: [:0]const u8, above: Id) Maker {
        const f = runtime(*const fn (Id, [*:0]const u8, usize) callconv(.c) Id, "objc_allocateClassPair");
        return .{ .class = f(above, name, 0) };
    }
    /// `code` is `fn (self: Id, sel: Sel, ...) callconv(.c) R`; `types` is
    /// the runtime's spelling of its signature ("v@:@").
    pub fn add(m: Maker, comptime name: [:0]const u8, code: anytype, comptime types: [:0]const u8) void {
        const f = runtime(*const fn (Id, Sel, *const anyopaque, [*:0]const u8) callconv(.c) Bool, "class_addMethod");
        _ = f(m.class, selector(name), @ptrCast(code), types);
    }
    pub fn protocol(m: Maker, comptime name: [:0]const u8) void {
        const p = runtime(*const fn ([*:0]const u8) callconv(.c) Id, "objc_getProtocol")(name) orelse return;
        _ = runtime(*const fn (Id, Id) callconv(.c) Bool, "class_addProtocol")(m.class, p);
    }
    pub fn register(m: Maker) Id {
        runtime(*const fn (Id) callconv(.c) void, "objc_registerClassPair")(m.class);
        return m.class;
    }
};

/// A block: a function of ours that a framework calls later, mostly on a
/// thread of its own. `code` is `fn (b: *const Block, ...) callconv(.c) R`,
/// `types` the runtime's spelling of its signature ("v24@?0@8@16"), `with` a
/// number for it. Who keeps a block copies it, so this one may go as soon as
/// the call that takes it is over; what `with` leads to may not.
/// (Block_layout of the Blocks runtime, the same on both processors)
pub const Block = extern struct {
    isa: Id,
    flags: c_int,
    reserved: c_int = 0,
    code: *const anyopaque,
    about: *const About,
    with: usize,

    const About = extern struct { reserved: usize = 0, size: usize, types: [*:0]const u8 };

    pub fn of(code: anytype, comptime types: [:0]const u8, with: usize) Block {
        const S = struct {
            const about: About = .{ .size = @sizeOf(Block), .types = types.ptr };
        };
        return .{
            .isa = symbol(*anyopaque, "_NSConcreteStackBlock") orelse @panic("macOS has no blocks"),
            .flags = 1 << 30, // (BLOCK_HAS_SIGNATURE)
            .code = @ptrCast(code),
            .about = &S.about,
            .with = with,
        };
    }
    /// As an argument of `send`.
    pub fn id(b: *const Block) Id {
        return @ptrCast(@constCast(b));
    }
};

test "strings there and back" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const pool = Pool.open();
    defer pool.close();
    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Grüße, 世界 👋", utf8(string("Grüße, 世界 👋"), &out).?);
    try std.testing.expectEqual(null, utf8(string("longer than four"), out[0..4]));
    try std.testing.expectEqual(0, send(usize, null, "length", .{}));
}

test "every name has its own place" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    _ = framework("Foundation");
    try std.testing.expect(class("NSString") != class("NSValue"));
    try std.testing.expect(selector("length") != selector("count"));
}

test "structs come back whole" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const pool = Pool.open();
    defer pool.close();
    _ = framework("Foundation");
    const r = Rect{ .x = 1, .y = 2, .w = 30, .h = 40 };
    const v = send(Id, class("NSValue"), "valueWithRect:", .{r});
    try std.testing.expectEqual(r, send(Rect, v, "rectValue", .{}));
}

test "a block is called, with its number" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const pool = Pool.open();
    defer pool.close();
    _ = framework("Foundation");
    const S = struct {
        var sum: usize = 0;
        fn each(b: *const Block, _: Id, at: usize, _: *Bool) callconv(.c) void {
            sum += b.with + at;
        }
    };
    const one = string("one");
    const list = send(Id, send(Id, class("NSArray"), "arrayWithObject:", .{one}), "arrayByAddingObject:", .{one});
    const b: Block = .of(&S.each, "v32@?0@8Q16^B24", 20);
    send(void, list, "enumerateObjectsUsingBlock:", .{b.id()});
    try std.testing.expectEqual(41, S.sum);
}
