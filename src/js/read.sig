//! Looks whether a program can be read, and where not. Nothing of it is run,
//! and no functions of the language are there, so it starts fast and small.
const std = @import("std");
const parser = @import("parser.sig");
const Vm = @import("vm.sig").Vm;

pub const Mistake = struct {
    line: u32 = 0,
    column: u32 = 0,
    buf: [200]u8 = undefined,
    len: usize = 0,

    pub fn text(m: *const Mistake) []const u8 {
        return m.buf[0..m.len];
    }
    /// Of two readings, the one that came further met the true mistake.
    pub fn further(m: *const Mistake, than: *const Mistake) bool {
        return m.line > than.line or (m.line == than.line and m.column > than.column);
    }
};

/// Stays where it is; any thread may use it, one at a time.
pub const Reader = struct {
    vm: Vm = undefined,

    pub const Options = struct {
        /// `function`: a piece that may stand inside an async function.
        kind: parser.Kind = .module,
        lang: parser.Lang = .js,
        /// The number of the first line.
        line: u32 = 1,
    };

    /// `memory`: the most for one program, a few hundred bytes for each word
    /// of it; only addresses are taken before it is needed.
    pub fn init(r: *Reader, memory: usize) error{ OutOfMemory, Broken }!void {
        return r.vm.init(.{ .memory = memory, .native_stack = 1 << 20, .library = false });
    }
    pub fn deinit(r: *Reader) void {
        r.vm.deinit();
    }
    /// Null: it can be read. Types of TypeScript are read, not checked.
    pub fn check(r: *Reader, src: []const u8, o: Options) ?Mistake {
        const vm = &r.vm;
        vm.enter();
        vm.stopped = false;
        // Nothing is collected while code is read, so it is done between two.
        if (vm.heap.live > vm.heap.trigger) vm.collect();
        vm.syntax.len = 0;
        if (vm.compileAs(src, "code", o.line, o.kind, o.lang)) |_| return null else |_| {}
        const s = &vm.syntax;
        var m = Mistake{ .line = s.line, .column = s.column };
        const why: []const u8 = if (s.len > 0) s.message[0..s.len] else blk: {
            m.line = o.line;
            m.column = 1;
            break :blk "The code is too long to be read";
        };
        // (no half of a character at the end)
        m.len = why.len;
        while (m.len > 0 and !std.unicode.utf8ValidateSlice(why[0..m.len])) m.len -= 1;
        @memcpy(m.buf[0..m.len], why[0..m.len]);
        return m;
    }
};
