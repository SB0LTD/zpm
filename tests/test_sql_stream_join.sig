//! The joined and DISTINCT half of test_sql_stream_group.sig, as its own program:
//! only the functions called here are compiled.
const std = @import("std");
const stream = @import("test_sql_stream_group.sig");

pub fn main() !void {
    try stream.realisticDistinctDomain();
    try stream.distinctFallbackCases();
    try stream.joinedGroups();
    try stream.mixedInputs();
    std.debug.print("{{\"suite\":\"sql-stream-join\",\"pass\":true,\"assertions\":{d},\"joined_rows\":{d},\"joined_query_refs\":{d}}}\n", .{ stream.assertions, stream.count, stream.star_refs.len });
}
