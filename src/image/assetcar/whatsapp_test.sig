//! Integration check over real catalogs: decodes every rendition of the
//! four Assets.car files in WhatsApp for Mac and reports counts per body
//! type, failures (expected: none) and timings. Skips catalogs that are not
//! on disk; nothing from them is checked in.
//!
//! Needs the LZFSE/LZVN module (`compress`, zpm's src/compress/). Run from
//! the zpm root in WSL, e.g.:
//!
//!   sig test -O ReleaseFast --dep assetcar --dep compress --dep png_encode \
//!     -Mroot=src/image/assetcar/whatsapp_test.sig \
//!     --dep inflate -Massetcar=src/image/assetcar/assetcar.sig \
//!     --dep sig_mem -Minflate=src/core/inflate.sig -Msig_mem=src/core/sig_mem.sig \
//!     -Mcompress=src/compress/compress.sig -Mpng_encode=src/image/png_encode.sig
//!
//! Set ASSETCAR_PNG_DIR=/some/dir to dump a sample of decoded bitmaps as PNG,
//! and ASSETCAR_HASHES=/some/file to write "catalog name w h fnv1a" for every
//! directly decoded deepmap bitmap (for cross-checking another decoder).

const std = @import("std");
const assetcar = @import("assetcar");
const compress = @import("compress");
const png_encode = @import("png_encode");

const root = "/var/tmp/wa-mac/x/WhatsApp Installer/WhatsApp.app/Contents/";
const catalogs = [_][]const u8{
    root ++ "Resources/Assets.car",
    root ++ "Frameworks/SharedModules.framework/Versions/A/Resources/Assets.car",
    root ++ "PlugIns/Intents.appex/Contents/Resources/Assets.car",
    root ++ "PlugIns/ServiceExtension.appex/Contents/Resources/Assets.car",
};

// ── Codec adapters: zpm's compress module behind assetcar.Codecs ───────────

var lzfse_scratch: compress.lzfse.DecodeScratch = undefined;

fn lzfseDecode(src: []const u8, dst: []u8) assetcar.codec.Error!usize {
    return compress.lzfse.decode(dst, src, &lzfse_scratch) catch |e| switch (e) {
        error.OutputTooSmall => error.OutputTooSmall,
        else => error.Corrupt,
    };
}

fn lzvnDecode(src: []const u8, dst: []u8) assetcar.codec.Error!usize {
    return compress.lzvn.decode(dst, src) catch |e| switch (e) {
        error.OutputTooSmall => error.OutputTooSmall,
        else => error.Corrupt,
    };
}

const codecs: assetcar.Codecs = .{ .lzfse = &lzfseDecode, .lzvn = &lzvnDecode };

// ── Buffers (static: no allocator) ─────────────────────────────────────────

var file_buf: [16 << 20]u8 = undefined;
var out_buf: [16 << 20]u8 = undefined;
var scratch_buf: [48 << 20]u8 = undefined;
var png_buf: [24 << 20]u8 = undefined;
var rgba_buf: [16 << 20]u8 = undefined;
var hash_buf: [1 << 20]u8 = undefined;
var hash_len: usize = 0;

fn fnv1a(b: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (b) |x| h = (h ^ x) *% 0x100000001b3;
    return h;
}

const max_kinds = 32;

const Tally = struct {
    labels: [max_kinds][]const u8 = undefined,
    counts: [max_kinds]u32 = [_]u32{0} ** max_kinds,
    dumped: [max_kinds]u32 = [_]u32{0} ** max_kinds,
    n: usize = 0,

    fn slot(t: *Tally, label: []const u8) usize {
        for (t.labels[0..t.n], 0..) |l, i| {
            if (std.mem.eql(u8, l, label)) return i;
        }
        t.labels[t.n] = label;
        t.n += 1;
        return t.n - 1;
    }
};

fn kindLabel(cat: *const assetcar.Catalog, r: assetcar.Rendition) []const u8 {
    const csi = r.csi;
    if (csi.internalLink() != null) return "internal link (packed atlas crop)";
    switch (csi.bodyKind()) {
        .bitmap => {
            const b = csi.bitmapBody().?;
            return switch (b.compression) {
                .deepmap2 => blk: {
                    const inf = assetcar.deepmap.info(b.data) catch break :blk "deepmap2 (bad header)";
                    const kcbc = b.data.len >= 4 and std.mem.eql(u8, b.data[0..4], "KCBC");
                    break :blk switch (inf.method) {
                        1 => if (kcbc) "deepmap2 raw, KCBC" else "deepmap2 raw",
                        2 => if (kcbc) "deepmap2 default, KCBC" else "deepmap2 default",
                        3 => if (kcbc) "deepmap2 lossless, KCBC" else "deepmap2 lossless",
                        4 => if (kcbc) "deepmap2 palette, KCBC" else "deepmap2 palette",
                        else => "deepmap2 other",
                    };
                },
                .deepmap_lzfse => "deepmap (legacy)",
                .uncompressed => "uncompressed",
                .rle => "RLE",
                .zip => if (b.data.len >= 4 and std.mem.eql(u8, b.data[0..4], "KCBC")) "zip, KCBC" else "zip",
                .lzvn => "LZVN",
                .lzfse => if (b.data.len >= 4 and std.mem.eql(u8, b.data[0..4], "KCBC")) "LZFSE, KCBC" else "LZFSE",
                .palette_img => "palette-img",
                .jpeg_lzfse => "JPEG-LZFSE (encoded)",
                .astc => "ASTC (encoded)",
                .hevc => "HEVC (encoded)",
                .blurred => "blurred (encoded)",
                .dxtc => "DXTC (encoded)",
                _ => "unknown compression",
            };
        },
        .raw_data => {
            const raw = csi.rawBody().?;
            return switch (csi.pixel_format) {
                .svg => if (raw.compressed) "RAWD SVG, LZFSE" else "RAWD SVG",
                .pdf => if (raw.compressed) "RAWD PDF, LZFSE" else "RAWD PDF",
                .jpeg => "RAWD JPEG",
                .heif => "RAWD HEIF",
                else => if (raw.compressed) "RAWD DATA, LZFSE" else "RAWD DATA",
            };
        },
        .color => return "COLR colour",
        .multisize_set => return "SISM multisize set",
        .gradient => return "ARGG gradient",
        .none => return "no body",
        .unknown => return "unknown body",
    }
    _ = cat;
}

fn nanos(io: std.Io) i96 {
    return std.Io.Timestamp.now(io, .awake).nanoseconds;
}

fn dumpPng(io: std.Io, dir: []const u8, ci: usize, b: assetcar.Bitmap, name: []const u8) void {
    const n = @as(usize, b.width) * b.height;
    if (n * 4 > rgba_buf.len) return;
    for (0..n) |i| {
        var r: u32 = 0;
        var g: u32 = 0;
        var bl: u32 = 0;
        var a: u32 = 0;
        switch (b.format) {
            .bgra8 => {
                bl = b.pixels[i * 4];
                g = b.pixels[i * 4 + 1];
                r = b.pixels[i * 4 + 2];
                a = b.pixels[i * 4 + 3];
            },
            .ga8 => {
                r = b.pixels[i * 2];
                g = r;
                bl = r;
                a = b.pixels[i * 2 + 1];
            },
        }
        // Un-premultiply for viewing.
        if (a != 0 and a != 255) {
            r = @min(255, r * 255 / a);
            g = @min(255, g * 255 / a);
            bl = @min(255, bl * 255 / a);
        }
        rgba_buf[i * 4 ..][0..4].* = .{ @intCast(r), @intCast(g), @intCast(bl), @intCast(a) };
    }
    const len = png_encode.encodeRGBA(rgba_buf[0 .. n * 4], b.width, b.height, &png_buf) catch return;
    var path: [512]u8 = undefined;
    var clean: [128]u8 = undefined;
    const m = @min(name.len, clean.len);
    for (name[0..m], 0..) |ch, i| clean[i] = if (ch == '/' or ch == ' ') '_' else ch;
    const p = std.fmt.bufPrint(&path, "{s}/c{d}_{s}_{d}x{d}.png", .{ dir, ci, clean[0..m], b.width, b.height }) catch return;
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = png_buf[0..len] }) catch {};
}

/// The images WhatsApp's first screens ask `imageNamed:` for. Each must be
/// found in the app catalog or SharedModules, at 1x and 2x, and render to a
/// bitmap that is not blank. Most are crops of a packed atlas (INLK).
const first_screen = [_][]const u8{
    "FirstRunWA",           "FirstRunMenu",        "LogoOverQR",          "ReloadIcon",
    "MenuIconUpdates",      "MenuIconChats",       "MenuIconCommunities", "MenuIconNewGroupCall",
    "OutOfChatPlayButton",  "MicIcon175",          "MicIconMask175",      "audioBarCloseButton",
    "PersonalChatRoundSmall",
};

test "first-screen images render" {
    const io = std.testing.io;
    const png_dir: ?[]const u8 = std.testing.environ.getPosix("ASSETCAR_PNG_DIR");
    var found = [_]bool{false} ** first_screen.len;
    var seen: u32 = 0;
    var fails: u32 = 0;
    for (catalogs[0..2], 0..) |path, ci| {
        const data = std.Io.Dir.cwd().readFile(io, path, &file_buf) catch continue;
        seen += 1;
        const cat = try assetcar.Catalog.open(data);
        for (first_screen, 0..) |name, ni| {
            for ([_]u16{ 1, 2 }) |scale| {
                const r = (try cat.lookup(name, .{ .scale = scale })) orelse continue;
                found[ni] = true;
                const link = r.csi.internalLink();
                const sz = try assetcar.sizes(&cat, r);
                const content = assetcar.render(&cat, codecs, r, out_buf[0..sz.out], scratch_buf[0..sz.scratch]) catch |e| {
                    fails += 1;
                    std.debug.print("  FAIL {s} @{d}x: {s}\n", .{ name, scale, @errorName(e) });
                    continue;
                };
                switch (content) {
                    .bitmap => |b| {
                        const step: usize = if (b.format == .bgra8) 4 else 2;
                        var opaque_px: usize = 0;
                        var i: usize = step - 1;
                        while (i < b.pixels.len) : (i += step) {
                            if (b.pixels[i] != 0) opaque_px += 1;
                        }
                        std.debug.print("  c{d} {s} @{d}x -> {s} {d}x{d} {s} idiom {d} {s}, {d} visible px\n", .{
                            ci,                        name,     scale,    r.csi.name,
                            b.width,                   b.height, @tagName(b.format),
                            cat.keyValue(r.key, assetcar.Attr.idiom), if (link != null) "atlas crop" else "direct", opaque_px,
                        });
                        if (opaque_px == 0) {
                            fails += 1;
                            std.debug.print("  FAIL {s} @{d}x: blank\n", .{ name, scale });
                        }
                        if (png_dir) |dir| dumpPng(io, dir, ci, b, name);
                    },
                    else => |c| {
                        fails += 1;
                        std.debug.print("  FAIL {s} @{d}x: not a bitmap ({s})\n", .{ name, scale, @tagName(c) });
                    },
                }
            }
        }
    }
    if (seen == 0) return error.SkipZigTest;
    for (first_screen, found) |name, f| {
        if (!f) {
            fails += 1;
            std.debug.print("  FAIL {s}: not found\n", .{name});
        }
    }
    try std.testing.expectEqual(@as(u32, 0), fails);
}

test "decode every rendition of WhatsApp's asset catalogs" {
    const io = std.testing.io;
    const png_dir: ?[]const u8 = std.testing.environ.getPosix("ASSETCAR_PNG_DIR");
    const hash_path: ?[]const u8 = std.testing.environ.getPosix("ASSETCAR_HASHES");
    var total_fail: u32 = 0;
    var seen: u32 = 0;
    for (catalogs, 0..) |path, ci| {
        const data = std.Io.Dir.cwd().readFile(io, path, &file_buf) catch {
            std.debug.print("skip (not found): {s}\n", .{path});
            continue;
        };
        seen += 1;
        const cat = try assetcar.Catalog.open(data);
        var tally: Tally = .{};
        var fails: u32 = 0;
        var count: u32 = 0;
        var pixels: u64 = 0;
        const t0 = nanos(io);
        var it = try cat.renditions();
        while (try it.next()) |r| {
            count += 1;
            const label = kindLabel(&cat, r);
            const s = tally.slot(label);
            tally.counts[s] += 1;
            const sz = assetcar.sizes(&cat, r) catch |e| {
                fails += 1;
                std.debug.print("  FAIL sizes {s} ({s}): {s}\n", .{ r.csi.name, label, @errorName(e) });
                continue;
            };
            if (sz.out > out_buf.len or sz.scratch > scratch_buf.len) {
                fails += 1;
                std.debug.print("  FAIL buffers {s}: out {d} scratch {d}\n", .{ r.csi.name, sz.out, sz.scratch });
                continue;
            }
            const content = assetcar.render(&cat, codecs, r, out_buf[0..sz.out], scratch_buf[0..sz.scratch]) catch |e| {
                fails += 1;
                std.debug.print("  FAIL render {s} ({s}, {d}x{d}): {s}\n", .{ r.csi.name, label, r.csi.width, r.csi.height, @errorName(e) });
                continue;
            };
            switch (content) {
                .bitmap => |b| {
                    pixels += @as(u64, b.width) * b.height;
                    if (b.width != r.csi.width or b.height != r.csi.height) {
                        fails += 1;
                        std.debug.print("  FAIL geometry {s}\n", .{r.csi.name});
                    }
                    const direct = if (r.csi.bitmapBody()) |bb| bb.compression == .deepmap2 else false;
                    if (hash_path != null and direct and r.csi.internalLink() == null) {
                        const line = std.fmt.bufPrint(hash_buf[hash_len..], "{d} {s} {d} {d} {x:0>16}\n", .{ ci, r.csi.name, b.width, b.height, fnv1a(b.pixels) }) catch "";
                        hash_len += line.len;
                    }
                    if (png_dir) |dir| {
                        if (tally.dumped[s] < 4) {
                            tally.dumped[s] += 1;
                            dumpPng(io, dir, ci, b, r.csi.name);
                        }
                    }
                },
                .data => |d| {
                    const ok = switch (d.kind) {
                        .svg => std.mem.indexOf(u8, d.bytes[0..@min(d.bytes.len, 256)], "<") != null,
                        .pdf => std.mem.startsWith(u8, d.bytes, "%PDF"),
                        .jpeg => std.mem.startsWith(u8, d.bytes, "\xff\xd8"),
                        else => true,
                    };
                    if (!ok) {
                        fails += 1;
                        std.debug.print("  FAIL data signature {s}\n", .{r.csi.name});
                    }
                },
                else => {},
            }
        }
        const t1 = nanos(io);

        // Second pass: each atlas once, links cropped from it (what a
        // caching caller pays).
        const t2 = nanos(io);
        var it2 = try cat.renditions();
        while (try it2.next()) |r| {
            if (r.csi.internalLink() != null) continue;
            const sz = assetcar.sizes(&cat, r) catch continue;
            _ = assetcar.render(&cat, codecs, r, out_buf[0..sz.out], scratch_buf[0..sz.scratch]) catch continue;
        }
        const t3 = nanos(io);

        std.debug.print("\ncatalog {d}: {s}\n  {d} bytes, {d} renditions, CoreUI {d}, {s}\n", .{ ci, path, data.len, count, cat.header.coreui_version, cat.header.main_version });
        for (tally.labels[0..tally.n], tally.counts[0..tally.n]) |l, n| std.debug.print("  {d:>6}  {s}\n", .{ n, l });
        std.debug.print("  failures: {d}\n  decode all (links re-decode their atlas): {d} ms, {d} Mpx out\n  decode all but links (each atlas once): {d} ms\n", .{
            fails,
            @divTrunc(t1 - t0, 1_000_000),
            pixels / 1_000_000,
            @divTrunc(t3 - t2, 1_000_000),
        });
        total_fail += fails;
    }
    if (hash_path) |hp| std.Io.Dir.cwd().writeFile(io, .{ .sub_path = hp, .data = hash_buf[0..hash_len] }) catch {};
    if (seen == 0) return error.SkipZigTest;
    try std.testing.expectEqual(@as(u32, 0), total_fail);
}

test "lookup finds WhatsApp icons by name and traits" {
    const io = std.testing.io;
    const data = std.Io.Dir.cwd().readFile(io, catalogs[0], &file_buf) catch return error.SkipZigTest;
    const cat = try assetcar.Catalog.open(data);
    const names = [_][]const u8{ "IconSend", "phoneDropDown", "wds_ic_whatsapp", "whatsapp_Filled_24", "PSAChatSMBFullScreen" };
    const traits = [_]assetcar.Traits{
        .{ .scale = 1 },
        .{ .scale = 2 },
        .{ .scale = 2, .appearance = .dark },
        .{ .scale = 2, .direction = .right_to_left },
    };
    var storage: [8192]assetcar.IndexEntry = undefined;
    const ix = try cat.buildIndex(&storage);
    for (names) |n| {
        for (traits) |t| {
            const a = try cat.lookup(n, t);
            const b = try cat.lookupIndexed(&ix, n, t);
            if (a) |r| {
                std.debug.print("  {s} @{d}x {s} {s}: {s} {d}x{d} scale {d} layout {d} template {s}\n", .{
                    n,                                   t.scale,          @tagName(t.appearance), @tagName(t.direction), r.csi.name,
                    r.csi.width,                         r.csi.height,     r.csi.scale_x100,       r.csi.layout,          @tagName(r.csi.templateMode()),
                });
                try std.testing.expect(b != null);
                try std.testing.expect(r.key.ptr == b.?.key.ptr);
            } else {
                std.debug.print("  {s}: not found\n", .{n});
                try std.testing.expect(b == null);
            }
        }
    }
    // Names that look like the app's own logo, for imageNamed: callers.
    var fit = try cat.facets();
    std.debug.print("  facets containing \"WhatsApp\":", .{});
    while (try fit.next()) |f| {
        if (std.ascii.findIgnoreCase(f.name, "whatsapp") != null) std.debug.print(" {s};", .{f.name});
    }
    std.debug.print("\n", .{});
    // Lookup speed.
    const t0 = nanos(io);
    var found: u32 = 0;
    for (0..1000) |_| {
        if (try cat.lookupIndexed(&ix, "IconSend", .{})) |_| found += 1;
    }
    const t1 = nanos(io);
    for (0..100) |_| {
        if (try cat.lookup("IconSend", .{})) |_| found += 1;
    }
    const t2 = nanos(io);
    std.debug.print("  lookup: indexed {d} ns, scan {d} ns (per call)\n", .{ @divTrunc(t1 - t0, 1000), @divTrunc(t2 - t1, 100) });
    try std.testing.expectEqual(@as(u32, 1100), found);
}
