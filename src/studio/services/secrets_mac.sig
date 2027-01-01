//! How a secret is sealed on macOS: ChaCha20-Poly1305 with one key of 32
//! random bytes that is kept in the user's login keychain, as a generic
//! password. The keychain may ask the user; when it refuses, nothing is
//! sealed and nothing is opened.
//!
//! Sealed bytes: "SBK1", 12 random bytes, the ciphertext, 16 bytes of tag.
const std = @import("std");
const objc = @import("objc");
const aead = @import("chacha20poly1305");
const worker = @import("worker_thread");
const secrets = @import("secrets.sig");
const sys = @import("sys.sig");
const Id = objc.Id;

const mark = "SBK1";
const head = mark.len + aead.NONCE_LEN;
/// How much longer sealed bytes are.
pub const extra = head + aead.TAG_LEN;
const account = "file key";

/// Seals within `out`, which has `extra` bytes more than `plain`. Null: the
/// keychain gives no key.
pub fn seal(plain: []const u8, purpose: []const u8, out: []u8) ?[]const u8 {
    if (out.len < plain.len + extra) return null;
    const k = key(true) orelse return null;
    out[0..mark.len].* = mark.*;
    const nonce = out[mark.len..][0..aead.NONCE_LEN];
    sys.random(nonce);
    const body = out[head..][0..plain.len];
    @memcpy(body, plain);
    aead.seal(k, nonce, body, purpose, out[head + plain.len ..][0..aead.TAG_LEN]);
    return out[0 .. plain.len + extra];
}

/// Opens in place. Null: damaged, sealed with another key, or no key.
pub fn open(sealed: []u8, purpose: []const u8) ?[]u8 {
    if (sealed.len < extra or !std.mem.eql(u8, sealed[0..mark.len], mark)) return null;
    const k = key(false) orelse return null;
    const body = sealed[head .. sealed.len - aead.TAG_LEN];
    return if (aead.open(k, sealed[mark.len..][0..aead.NONCE_LEN], body, purpose, sealed[sealed.len - aead.TAG_LEN ..][0..aead.TAG_LEN])) body else null;
}

/// Pages of the system for a while: for what is too long for a stack.
pub fn room(size: usize) ?[]align(std.heap.page_size_min) u8 {
    return std.posix.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0) catch null;
}
pub fn leave(pages: []align(std.heap.page_size_min) u8) void {
    std.crypto.secureZero(u8, pages);
    std.posix.munmap(pages);
}

// ── The key ─────────────────────────────────────────────────────────────────

/// Asked for once: the keychain may put a question to the user each time.
const Kept = struct {
    var lock: worker.Mutex = .{};
    var have: bool = false;
    var bytes: [aead.KEY_LEN]u8 = undefined;
};

fn key(make: bool) ?*const [aead.KEY_LEN]u8 {
    Kept.lock.lock();
    defer Kept.lock.unlock();
    if (!Kept.have) Kept.have = fetch(make);
    return if (Kept.have) &Kept.bytes else null;
}

const ok = 0;
const not_found = -25300; // errSecItemNotFound
const already_there = -25299; // errSecDuplicateItem

fn fetch(make: bool) bool {
    const pool = objc.Pool.open();
    defer pool.close();
    switch (read()) {
        ok => return true,
        // Only then: a key that is there but was refused must stay the one
        // that opens what was sealed with it.
        not_found => if (!make) return false,
        else => return false,
    }
    var fresh: [aead.KEY_LEN]u8 = undefined;
    defer std.crypto.secureZero(u8, &fresh);
    sys.random(&fresh);
    const item = query() orelse return false;
    const data = objc.send(Id, objc.class("NSData"), "dataWithBytes:length:", .{ @as(?*const anyopaque, &fresh), @as(usize, fresh.len) });
    if (data == null or !put(item, "kSecValueData", data) or !put(item, "kSecAttrLabel", objc.string(secrets.service))) return false;
    const add = objc.symbol(*const fn (Id, ?*Id) callconv(.c) i32, "SecItemAdd") orelse return false;
    const code = add(item, null);
    if (code != ok and code != already_there) return false;
    // Read back: another process may have been first, and a key that can not
    // be read must not seal anything.
    return read() == ok;
}

fn read() i32 {
    const item = query() orelse return -1;
    const yes = objc.send(Id, objc.class("NSNumber"), "numberWithBool:", .{@as(objc.Bool, 1)});
    if (!put(item, "kSecReturnData", yes)) return -1;
    const copy = objc.symbol(*const fn (Id, *Id) callconv(.c) i32, "SecItemCopyMatching") orelse return -1;
    var data: Id = null;
    const code = copy(item, &data);
    if (code != ok) return code;
    defer objc.send(void, data, "release", .{});
    if (objc.send(usize, data, "length", .{}) != Kept.bytes.len) return -1;
    objc.send(void, data, "getBytes:length:", .{ @as(*anyopaque, &Kept.bytes), @as(usize, Kept.bytes.len) });
    return ok;
}

/// What names the key: an NSMutableDictionary, which is a CFDictionary too.
fn query() Id {
    if (!objc.framework("Foundation") or !objc.framework("Security")) return null;
    const d = objc.send(Id, objc.class("NSMutableDictionary"), "dictionary", .{});
    const named = d != null and
        put(d, "kSecClass", objc.constant("kSecClassGenericPassword")) and
        put(d, "kSecAttrService", objc.string(secrets.service)) and
        put(d, "kSecAttrAccount", objc.string(account));
    return if (named) d else null;
}
fn put(d: Id, comptime name: [:0]const u8, value: Id) bool {
    const k = objc.constant(name);
    if (k == null or value == null) return false;
    objc.send(void, d, "setObject:forKey:", .{ value, k });
    return true;
}

/// Takes the key out of the keychain: everything sealed with it is lost.
/// For tests, which use a service of their own.
pub fn forget() void {
    const pool = objc.Pool.open();
    defer pool.close();
    Kept.lock.lock();
    defer Kept.lock.unlock();
    std.crypto.secureZero(u8, &Kept.bytes);
    Kept.have = false;
    const item = query() orelse return;
    const delete = objc.symbol(*const fn (Id) callconv(.c) i32, "SecItemDelete") orelse return;
    _ = delete(item);
}

// ── Tests ───────────────────────────────────────────────────────────────────
const testing = std.testing;

test "secrets on macOS: a key in the keychain, and what it opens" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    forget();
    defer forget();
    var out: [64]u8 = undefined;
    var copy: [64]u8 = undefined;
    // Nothing is made only to look.
    out[0..mark.len].* = mark.*;
    try testing.expect(open(out[0..], "p") == null);
    try testing.expectEqual(not_found, readAgain());

    const sealed = seal("a small secret", "p", &out).?;
    try testing.expectEqual(14 + extra, sealed.len);
    try testing.expect(std.mem.find(u8, sealed, "small") == null);
    // As a program started later: the key comes from the keychain.
    Kept.have = false;
    @memcpy(copy[0..sealed.len], sealed);
    try testing.expectEqualStrings("a small secret", open(copy[0..sealed.len], "p").?);
    @memcpy(copy[0..sealed.len], sealed);
    try testing.expect(open(copy[0..sealed.len], "q") == null);
    try testing.expect(seal("x", "p", out[0..extra]) == null);
}
fn readAgain() i32 {
    const pool = objc.Pool.open();
    defer pool.close();
    return read();
}
