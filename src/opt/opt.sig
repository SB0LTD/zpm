//! @zpm/opt: an optimizing code generator for one function at a time.
//!
//! The front end builds a `Func` in memory it owns (ir.sig says what the operations mean),
//! calls `optimize`, then `generate` with a sink that takes the machine instructions. No
//! allocator, no global state: functions can be compiled on any number of threads, each with
//! its own memory. `error.NoSpace` and `error.Unsupported` leave nothing behind; the front
//! end then takes another way.

const std = @import("std");
pub const ir = @import("ir.sig");
pub const cfg = @import("cfg.sig");
pub const inliner = @import("inline.sig");
pub const whole = @import("whole.sig");
pub const compact = @import("compact.sig");
pub const copies = @import("copies.sig");
pub const known = @import("known.sig");
pub const slices = @import("slices.sig");
pub const jumps = @import("jumps.sig");
pub const lto = @import("lto.sig");
pub const mem2reg = @import("mem2reg.sig");
pub const variables = @import("variables.sig");
pub const simplify = @import("simplify.sig");
pub const sanitize = @import("sanitize.sig");
pub const ubsan = @import("ubsan.sig");
pub const coverage = @import("coverage.sig");
pub const protect = @import("protect.sig");
pub const loops = @import("loops.sig");
pub const switches = @import("switches.sig");
pub const vector = @import("vector.sig");
pub const counters = @import("counters.sig");
pub const shape = @import("shape.sig");
pub const pointers = @import("pointers.sig");
pub const placement = @import("placement.sig");
pub const dse = @import("dse.sig");
pub const combine = @import("combine.sig");
pub const fuse = @import("fuse.sig");
pub const slp = @import("slp.sig");
pub const tails = @import("tails.sig");
pub const passes = @import("passes.sig");
pub const machine = @import("machine.sig");
pub const split64 = @import("split64.sig");
pub const softfloat32 = @import("softfloat32.sig");
pub const select = @import("select.sig");
pub const regalloc = @import("regalloc.sig");
pub const x86_vector = @import("x86_vector.sig");
pub const x86_lower = @import("x86_lower.sig");
pub const emit = @import("emit.sig");
pub const arm64 = @import("arm64.sig");
pub const loongarch64 = @import("loongarch64.sig");
pub const ppc64 = @import("ppc64.sig");
pub const s390x = @import("s390x.sig");
pub const sparc64 = @import("sparc64.sig");
pub const riscv64 = @import("riscv64.sig");
pub const mips = @import("mips.sig");
pub const arm32 = @import("arm32.sig");
pub const x86_32 = @import("x86_32.sig");
pub const bpf = @import("bpf.sig");
pub const bpf_asm = @import("bpf_asm.sig");
pub const avr = @import("avr.sig");
pub const avr_asm = @import("avr_asm.sig");
pub const m68k = @import("m68k.sig");
pub const m68k_asm = @import("m68k_asm.sig");
pub const m68k_long = @import("m68k_long.sig");
pub const wasm = @import("wasm.sig");
pub const softfloat = @import("softfloat.sig");
pub const cabi = @import("cabi.sig");
pub const overalign = @import("overalign.sig");
pub const prefetch = @import("prefetch.sig");
pub const print = @import("print.sig");
pub const testing = @import("testing.sig");
pub const testing_x86_32 = @import("testing_x86_32.sig");
pub const testing32 = @import("testing32.sig");

pub const Func = ir.Func;
pub const Scratch = ir.Scratch;
pub const Error = ir.Error;

/// The machine-independent part.
pub fn optimize(f: *Func, s: *Scratch, o: vector.Options) Error!void {
    return optimizeWith(f, s, o, struct {
        inline fn after(_: @This(), _: []const u8) Error!void {}
    }{});
}

/// The same, telling `watch` after every pass.
pub fn optimizeWith(f: *Func, s: *Scratch, o: vector.Options, watch: anytype) !void {
    if (!o.tables) _ = try switches.lower(f, s);
    try cfg.analyze(f, s);
    try watch.after("switches");
    for (0..4) |_| {
        if (!cfg.tidy(f)) break;
        try cfg.analyze(f, s);
    }
    try watch.after("tidy");
    if (!o.off.has(.rotate) and try loops.rotate(f, s)) try cfg.analyze(f, s);
    try watch.after("rotate");
    variables.begin(f, s);
    try mem2reg.run(f, s);
    f.vars.done = true;
    try watch.after("mem2reg");
    for (0..6) |n| {
        var changed = try simplify.run(f, s);
        try cfg.analyze(f, s);
        try watch.after("simplify");
        if (n < 3 and try copies.run(f)) {
            changed = true;
            try watch.after("copies");
            _ = try simplify.run(f, s);
            try cfg.analyze(f, s);
            try watch.after("simplify after copies");
        }
        // Addresses are simpler now: more of the slots are only loaded and stored.
        if (n < 2 and changed) {
            try mem2reg.run(f, s);
            try watch.after("mem2reg after simplify");
        }
        if (n < 3 and try slices.run(f, s)) {
            changed = true;
            try watch.after("slices");
            _ = try simplify.run(f, s);
            try cfg.analyze(f, s);
            try watch.after("simplify after slices");
        }
        if (n < 3 and !o.off.has(.thread) and try jumps.run(f, s)) {
            changed = true;
            try watch.after("jumps");
            _ = try simplify.run(f, s);
            try cfg.analyze(f, s);
            try watch.after("simplify after jumps");
        }
        if (!o.off.has(.thread) and try simplify.thread(f, s)) {
            changed = true;
            try cfg.analyze(f, s);
            try watch.after("thread");
        }
        if (cfg.tidy(f)) {
            changed = true;
            try cfg.analyze(f, s);
            try watch.after("tidy after thread");
        }
        if (!o.off.has(.@"if") and try simplify.ifConvert(f, s)) {
            changed = true;
            try cfg.analyze(f, s);
            try watch.after("ifConvert");
        }
        if (cfg.tidy(f)) {
            try cfg.analyze(f, s);
            try watch.after("tidy after ifConvert");
        }
        if (!changed) break;
    }
    if (f.threads) |t| {
        _ = try sanitize.run(f, s, t);
        try watch.after("sanitize");
    }
    if (!o.off.has(.counters) and try counters.run(f, s)) {
        try watch.after("counters");
        _ = try simplify.run(f, s);
        try cfg.analyze(f, s);
        try watch.after("simplify after counters");
    }
    if (o.unaligned and !o.off.has(.combine) and try combine.run(f, s)) try watch.after("combine");
    if (!o.off.has(.dse) and try dse.run(f, s)) try watch.after("dse");
    if (!o.off.has(.hoist) and try loops.hoist(f, s)) try cfg.analyze(f, s);
    try watch.after("hoist");
    if (!o.off.has(.halves)) _ = try mem2reg.halves(f, s);
    try watch.after("halves");
    _ = try simplify.run(f, s);
    try cfg.analyze(f, s);
    try watch.after("last simplify");
    if (cfg.tidy(f)) try cfg.analyze(f, s);
    try watch.after("last tidy");
    if (o.bytes >= 16 and !o.off.has(.shape) and try shape.run(f, s, o.small)) try watch.after("shape");
    if (!o.off.has(.vector) and try vector.run(f, s, o)) {
        try cfg.analyze(f, s);
        try watch.after("vector");
        try mem2reg.run(f, s);
        try watch.after("mem2reg after vector");
        _ = try simplify.run(f, s);
        try cfg.analyze(f, s);
        if (cfg.tidy(f)) try cfg.analyze(f, s);
        try watch.after("simplify after vector");
    }
    if (!o.off.has(.slp) and try slp.run(f, s, o)) {
        _ = try simplify.dce(f, s);
        try watch.after("slp");
    }
    if (!o.off.has(.carry) and try loops.carry(f, s)) {
        try cfg.analyze(f, s);
        try watch.after("carry");
        _ = try simplify.run(f, s);
        try cfg.analyze(f, s);
        if (cfg.tidy(f)) try cfg.analyze(f, s);
        try watch.after("simplify after carry");
    }
    if (o.fma and !o.off.has(.fuse) and try fuse.run(f, s)) try watch.after("fuse");
    if (!o.off.has(.tails) and try tails.run(f, s)) {
        try cfg.analyze(f, s);
        if (cfg.tidy(f)) try cfg.analyze(f, s);
        try watch.after("tails");
    }
    if (!o.off.has(.reduce) and try loops.reduce(f, s)) try watch.after("reduce");
    if (!o.off.has(.reduce) and loops.settled(f)) try watch.after("settled");
    _ = try simplify.dce(f, s);
    try watch.after("dce");
    // Last, so that only what is really in memory counts, and nothing moves the looks.
    // What is left says whether it has one.
    if (f.canary) |c| if (try protect.run(f, s, c)) try watch.after("protect") else {
        f.canary = null;
    };
}

/// The x86-64 part (the other processors have their own `generate`). `sink` has begin(Frame), label(block) and inst(emit.M).
pub fn generate(f: *Func, s: *Scratch, conf: emit.Config, sink: anytype) !emit.Frame {
    if (conf.regs.general and softfloat.hasFloats(f)) return error.Unsupported;
    if (conf.dynamic) try overalign.run(f, conf.in_align);
    try select.run(f, s, conf.feat);
    const r = try regalloc.run(f, s, conf.regs);
    return emit.run(f, s, conf, &r, sink);
}

test {
    _ = ir;
    _ = cfg;
    _ = inliner;
    _ = copies;
    _ = whole;
    _ = lto;
    _ = mem2reg;
    _ = variables;
    _ = simplify;
    _ = sanitize;
    _ = ubsan;
    _ = coverage;
    _ = protect;
    _ = loops;
    _ = switches;
    _ = vector;
    _ = counters;
    _ = shape;
    _ = pointers;
    _ = placement;
    _ = dse;
    _ = combine;
    _ = fuse;
    _ = slp;
    _ = tails;
    _ = passes;
    _ = prefetch;
    _ = overalign;
    _ = split64;
    _ = softfloat32;
    _ = arm32;
    _ = arm32.as;
    _ = arm32.thumb1;
    _ = arm32.vector;
    _ = @import("arm32_vector_test.sig");
    _ = select;
    _ = regalloc;
    _ = x86_vector;
    _ = x86_lower;
    _ = @import("x86_vector_test.sig");
    _ = emit;
    _ = arm64;
    _ = arm64.as;
    _ = arm64.vector;
    _ = machine;
    _ = @import("machine_test.sig");
    _ = @import("wasm_vector.sig");
    _ = @import("wasm_vector_test.sig");
    _ = loongarch64;
    _ = loongarch64.as;
    _ = @import("loongarch64_testing.sig");
    _ = ppc64;
    _ = ppc64.as;
    _ = @import("ppc64_testing.sig");
    _ = s390x;
    _ = s390x.as;
    _ = @import("s390x_testing.sig");
    _ = sparc64;
    _ = sparc64.as;
    _ = @import("sparc64_testing.sig");
    _ = @import("sparc32_testing.sig");
    _ = riscv64;
    _ = riscv64.as;
    _ = @import("riscv64_testing.sig");
    _ = mips;
    _ = mips.as;
    _ = @import("mips_testing.sig");
    _ = bpf;
    _ = bpf.as;
    _ = softfloat;
    _ = @import("softfloat_test.sig");
    _ = @import("bpf_testing.sig");
    _ = avr;
    _ = avr.as;
    _ = @import("avr_testing.sig");
    _ = m68k;
    _ = m68k_long;
    _ = m68k.as;
    _ = @import("m68k_testing.sig");
    _ = wasm;
    _ = wasm.as;
    _ = @import("wasm_testing.sig");
    _ = cabi;
    _ = print;
    _ = testing;
    _ = x86_32;
    _ = x86_32.as;
    _ = testing_x86_32;
    _ = testing32;
}
