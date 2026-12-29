//! @zpm/cxx: a C++ front end without an allocator (docs/CXX.md). Preprocessor, parser, names,
//! classes, overloads, constants, templates, and the names of the Itanium ABI. It makes a checked
//! tree of the program; code is not made from it yet.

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
    _ = @import("pp_test.sig");
    _ = @import("parse_test.sig");
}
