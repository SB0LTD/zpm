// Windows does not rename a file that a scanner still holds; see db_file.sig.
const std = @import("std");
const db = @import("db_file");
extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, ?*anyopaque) callconv(.winapi) *anyopaque;
extern "kernel32" fn CloseHandle(*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn CreateThread(?*anyopaque, usize, *const fn (?*anyopaque) callconv(.winapi) u32, ?*anyopaque, u32, ?*u32) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn Sleep(u32) callconv(.winapi) void;
extern "kernel32" fn DeleteFileW([*:0]const u16) callconv(.winapi) i32;
extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
const w = std.unicode.utf8ToUtf16LeStringLiteral;
fn hold(name: [*:0]const u16) *anyopaque {
    return CreateFileW(name, 0x80000000, 1, null, 2 + 2, 0x80, null); // OPEN_ALWAYS, share read only
}
fn later(h: ?*anyopaque) callconv(.winapi) u32 {
    Sleep(400);
    _ = CloseHandle(h.?);
    return 0;
}
test "a file held for a moment is renamed, one held for long is not" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    for ([_][*:0]const u16{ w("held-a"), w("held-b") }) |n| _ = DeleteFileW(n);
    _ = CreateThread(null, 0, later, hold(w("held-a")), 0, null);
    try db.publishNew("held-a", "held-b");
    // The target is there: at once, without waiting.
    _ = CloseHandle(hold(w("held-a")));
    const t = GetTickCount64();
    try std.testing.expectError(error.FileRenameFailed, db.publishNew("held-a", "held-b"));
    try std.testing.expect(GetTickCount64() - t < 300);
    _ = CreateThread(null, 0, later, hold(w("held-a")), 0, null);
    try db.replaceAtomic("held-a", "held-b");
    const h = hold(w("held-a"));
    try std.testing.expectError(error.FileRenameFailed, db.replaceAtomic("held-a", "held-c"));
    _ = CloseHandle(h);
    for ([_][*:0]const u16{ w("held-a"), w("held-b") }) |n| _ = DeleteFileW(n);
}
