//! @zpm/cxx: a C++ front end without an allocator (docs/CXX.md). Preprocessor, parser, names,
//! classes, overloads, constants, templates, and the names of the Itanium ABI. They make a checked
//! tree of the program; module.sig and lower.sig make the optimizer's IR (src/opt) from it.
//! variadic.sig and atomics.sig have both halves of what they are about.

pub const base = @import("base.sig");
pub const lex = @import("lex.sig");
pub const literal = @import("literal.sig");
pub const features = @import("features.sig");
pub const target = @import("target.sig");
pub const pp = @import("pp.sig");
pub const types = @import("types.sig");
pub const unit = @import("unit.sig");
pub const layout = @import("layout.sig");
pub const mangle = @import("mangle.sig");
pub const lookup = @import("lookup.sig");
pub const parser = @import("parser.sig");
pub const decl = @import("decl.sig");
pub const class = @import("class.sig");
pub const stmt = @import("stmt.sig");
pub const expr = @import("expr.sig");
pub const check = @import("check.sig");
pub const convert = @import("convert.sig");
pub const constant = @import("constant.sig");
pub const template = @import("template.sig");
pub const deduce = @import("deduce.sig");
pub const traits = @import("traits.sig");
pub const lambda = @import("lambda.sig");
pub const module = @import("module.sig");
pub const vtable = @import("vtable.sig");
pub const tables = @import("tables.sig");
pub const lower = @import("lower.sig");
pub const arith = @import("arith.sig");
pub const gen_expr = @import("gen_expr.sig");
pub const gen_object = @import("gen_object.sig");
pub const gen_stmt = @import("gen_stmt.sig");
pub const gen_virtual = @import("gen_virtual.sig");
pub const gen_unwind = @import("gen_unwind.sig");
pub const landing = @import("landing.sig");
pub const variadic = @import("variadic.sig");
pub const atomics = @import("atomics.sig");
pub const vectors = @import("vectors.sig");
pub const inline_asm = @import("inline_asm.sig");

test {
    _ = base;
    _ = lex;
    _ = literal;
    _ = features;
    _ = target;
    _ = pp;
    _ = types;
    _ = unit;
    _ = layout;
    _ = mangle;
    _ = lookup;
    _ = parser;
    _ = decl;
    _ = class;
    _ = stmt;
    _ = expr;
    _ = check;
    _ = convert;
    _ = constant;
    _ = template;
    _ = deduce;
    _ = traits;
    _ = lambda;
    _ = module;
    _ = vtable;
    _ = tables;
    _ = lower;
    _ = arith;
    _ = gen_expr;
    _ = gen_object;
    _ = gen_stmt;
    _ = gen_virtual;
    _ = gen_unwind;
    _ = landing;
    _ = variadic;
    _ = atomics;
    _ = vectors;
    _ = inline_asm;
    _ = @import("pp_test.sig");
    _ = @import("parse_test.sig");
    _ = @import("run_test.sig");
}
