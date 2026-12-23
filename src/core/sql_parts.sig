//! SQL engine parts that a contract tests on their own (Layer 0). A module
//! rooted inside src/core/sql cannot reach src/core (sig_text.sig, which
//! SASLprep imports, or src/core/unicode); this root sits one level up, so
//! each part keeps its real import graph.
pub const datetime_format = @import("sql/datetime_format.sig");
pub const expr = @import("sql/expr.sig");
pub const jsonb = @import("sql/jsonb.sig");
pub const numeric = @import("sql/numeric.sig");
