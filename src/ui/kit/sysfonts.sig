//! The system's installed fonts, for characters the bundled ones lack:
//! each file is mapped read-only on first use and stays mapped. Windows
//! and macOS; elsewhere `map` finds nothing and text falls back to stand-ins.

const std = @import("std");
const builtin = @import("builtin");
const face = @import("face.sig");

/// A family to fall back to: a file in the Windows fonts folder, and the
/// one for heavy text when there is one.
pub const Entry = struct {
    file: []const u8,
    bold: []const u8 = "",
    /// Which face of a collection.
    index: u32 = 0,
    role: Role = .text,
};

pub const Role = enum { text, emoji };

/// Tried in this order. Han characters that Chinese, Japanese and Korean
/// draw differently take the first family that has them.
pub const entries = if (mac) mac_fonts else windows_fonts;

const windows_fonts = [_]Entry{
    .{ .file = "seguiemj.ttf", .role = .emoji },
    .{ .file = "segoeui.ttf", .bold = "segoeuib.ttf" }, // Arabic, Armenian, Georgian, more Latin
    .{ .file = "seguisym.ttf" }, // symbols, arrows, mathematics, Braille
    .{ .file = "msyh.ttc", .bold = "msyhbd.ttc" }, // Simplified Chinese, kana
    .{ .file = "YuGothR.ttc", .bold = "YuGothB.ttc" }, // Japanese
    .{ .file = "msjh.ttc", .bold = "msjhbd.ttc" }, // Traditional Chinese
    .{ .file = "malgun.ttf", .bold = "malgunbd.ttf" }, // Korean
    .{ .file = "LeelawUI.ttf", .bold = "LeelaUIb.ttf" }, // Thai, Lao, Khmer
    .{ .file = "Nirmala.ttc", .index = 0 }, // the Indic scripts
    .{ .file = "ebrima.ttf", .bold = "ebrimabd.ttf" }, // Ethiopic, N'Ko, Tifinagh
    .{ .file = "gadugi.ttf", .bold = "gadugib.ttf" }, // Cherokee, Canadian syllabics
    .{ .file = "mmrtext.ttf", .bold = "mmrtextb.ttf" }, // Myanmar
    .{ .file = "himalaya.ttf" }, // Tibetan
    .{ .file = "monbaiti.ttf" }, // Mongolian
    .{ .file = "msyi.ttf" }, // Yi
    .{ .file = "seguihis.ttf" }, // historic scripts
    .{ .file = "simsunb.ttf" }, // rare Han (extension B)
    .{ .file = "msgothic.ttc" }, // older Windows: Japanese
    .{ .file = "simsun.ttc" }, // older Windows: Chinese
    .{ .file = "arial.ttf", .bold = "arialbd.ttf" },
};

/// Below /System/Library/Fonts. A file that this macOS lacks is skipped.
/// Apple's picture font is one of bitmaps in an Apple form.
const mac_fonts = [_]Entry{
    .{ .file = "Apple Color Emoji.ttc", .role = .emoji },
    .{ .file = "SFNS.ttf" }, // more Latin, Greek, Cyrillic, the keys' signs
    .{ .file = "HelveticaNeue.ttc" },
    .{ .file = "Apple Symbols.ttf" }, // symbols, arrows, mathematics
    .{ .file = "Supplemental/Arial Unicode.ttf" }, // nearly everything, plainly
    .{ .file = "Hiragino Sans GB.ttc", .bold = "Hiragino Sans GB.ttc" }, // Simplified Chinese
    .{ .file = "STHeiti Light.ttc" },
    .{ .file = "ヒラギノ角ゴシック W3.ttc", .bold = "ヒラギノ角ゴシック W6.ttc" }, // Japanese
    .{ .file = "AppleSDGothicNeo.ttc" }, // Korean
    .{ .file = "GeezaPro.ttc" }, // Arabic
    .{ .file = "ArialHB.ttc" }, // Hebrew
    .{ .file = "ThonburiUI.ttc" }, // Thai
    .{ .file = "Kohinoor.ttc" }, // Devanagari
    .{ .file = "NotoSansArmenian.ttc" },
    .{ .file = "Supplemental/Arial.ttf", .bold = "Supplemental/Arial Bold.ttf" },
};

const windows = builtin.os.tag == .windows;
const mac = builtin.os.tag == .macos;

const HANDLE = *anyopaque;
extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, ?HANDLE) callconv(.c) ?HANDLE;
extern "kernel32" fn GetFileSizeEx(HANDLE, *i64) callconv(.c) c_int;
extern "kernel32" fn CreateFileMappingW(HANDLE, ?*anyopaque, u32, u32, u32, ?[*:0]const u16) callconv(.c) ?HANDLE;
extern "kernel32" fn MapViewOfFile(HANDLE, u32, u32, u32, usize) callconv(.c) ?[*]const u8;
extern "kernel32" fn CloseHandle(HANDLE) callconv(.c) c_int;
extern "kernel32" fn GetWindowsDirectoryW([*]u16, u32) callconv(.c) u32;

/// Map `file` from the system's fonts folder; null when it is not there.
pub fn map(file: []const u8) ?[]const u8 {
    if (mac) return mapMac(file);
    if (!windows) return null;
    var path: [320:0]u16 = undefined;
    var n: usize = GetWindowsDirectoryW(&path, 260);
    if (n == 0 or n >= 260) return null;
    for ("\\Fonts\\") |c| {
        path[n] = c;
        n += 1;
    }
    if (file.len == 0 or file.len > 40) return null;
    for (file) |c| {
        path[n] = c;
        n += 1;
    }
    path[n] = 0;
    // GENERIC_READ, shared with every use, OPEN_EXISTING
    const h = CreateFileW(@ptrCast(&path), 0x8000_0000, 7, null, 3, 0x80, null) orelse return null;
    if (@intFromPtr(h) == std.math.maxInt(usize)) return null;
    defer _ = CloseHandle(h);
    var size: i64 = 0;
    if (GetFileSizeEx(h, &size) == 0 or size < 12 or size > 0x6000_0000) return null;
    const m = CreateFileMappingW(h, null, 2, 0, 0, null) orelse return null; // PAGE_READONLY
    defer _ = CloseHandle(m);
    const p = MapViewOfFile(m, 4, 0, 0, 0) orelse return null; // FILE_MAP_READ
    return p[0..@intCast(size)];
}

fn mapMac(file: []const u8) ?[]const u8 {
    var path: [256]u8 = undefined;
    const name = std.fmt.bufPrintSentinel(&path, "/System/Library/Fonts/{s}", .{file}, 0) catch return null;
    const fd = std.c.open(name, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return null;
    defer _ = std.c.close(fd);
    const end = std.c.lseek(fd, 0, 2);
    if (end < 12 or end > 0x6000_0000) return null;
    const p = std.c.mmap(null, @intCast(end), .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
    if (p == std.c.MAP_FAILED) return null;
    return @as([*]const u8, @ptrCast(p))[0..@intCast(end)];
}

const State = enum { untried, missing, open };
const Slot = struct { state: State = .untried, face: face.Face = undefined };

/// The system fonts opened so far.
pub const Set = struct {
    regular: [entries.len]Slot = @splat(.{}),
    bold: [entries.len]Slot = @splat(.{}),
    /// Off: as if no system font were installed (for tests that must not
    /// depend on the machine).
    enabled: bool = true,

    /// Family `i`, heavy if asked for and installed.
    pub fn get(s: *Set, i: usize, heavy: bool) ?*const face.Face {
        if (!s.enabled) return null;
        const e = entries[i];
        if (heavy and e.bold.len > 0) {
            if (load(&s.bold[i], e.bold, e.index)) |f| return f;
        }
        return load(&s.regular[i], e.file, e.index);
    }

    fn load(slot: *Slot, file: []const u8, index: u32) ?*const face.Face {
        if (slot.state == .untried) {
            slot.state = .missing;
            if (map(file)) |bytes| {
                if (face.Face.open(bytes, index)) |f| {
                    slot.face = f;
                    slot.state = .open;
                }
            }
        }
        return if (slot.state == .open) &slot.face else null;
    }
};
