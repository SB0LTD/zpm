//! @zpm/cxx: memory and files in memory, for tests. The memory is shared: one test at a time.

const std = @import("std");
const base = @import("base.sig");
const pp = @import("pp.sig");

pub var memory: [96 << 20]u8 align(16) = undefined;

pub const FileText = struct { []const u8, []const u8 };

pub const MemoryFiles = struct {
    list: []const FileText,

    pub fn files(m: *const MemoryFiles) pp.Files {
        return .{ .ctx = @constCast(m), .read = read };
    }
    fn read(ctx: *anyopaque, path: []const u8) ?[]const u8 {
        const m: *const MemoryFiles = @ptrCast(@alignCast(ctx));
        for (m.list) |f| if (std.mem.eql(u8, f[0], path)) return f[1];
        return null;
    }
};

pub const small: pp.Caps = .{
    .macros = 2000,
    .bodies = 10_000,
    .work = 20_000,
    .args = 20_000,
    .contexts = 512,
    .files = 200,
    .conditionals = 64,
    .out = 20_000,
    .diagnostics = 100,
    .param_names = 1000,
    .places = 2000,
    .lines = 2000,
    .tables = 100,
};

/// A preprocessor over files in memory; `main.cc` is the first.
pub const Bench = struct {
    symbols: base.Symbols,
    log: base.Log,
    source: MemoryFiles,
    p: pp.Preprocessor,

    pub fn setup(b: *Bench, a: *base.Arena, list: []const FileText, options: pp.Options) !void {
        b.symbols = try .init(a, 8000, 200_000);
        b.log = try .init(a, 100);
        b.source = .{ .list = list };
        b.p = try .init(a, &b.symbols, &b.log, b.source.files(), options, small);
    }

    /// The tokens as text, one space where there was any.
    pub fn text(b: *Bench, buf: []u8) ![]const u8 {
        var w: std.Io.Writer = .fixed(buf);
        for (b.p.out.slice(), 0..) |t, i| {
            if (t.kind == .eof) break;
            if (i != 0 and (t.flags.space or t.flags.bol)) try w.writeByte(' ');
            try w.writeAll(if (t.sym == base.none) t.kind.punct() else b.symbols.text(t.sym));
        }
        return w.buffered();
    }
};
