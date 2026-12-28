//! Result sets of sp_describe_first_result_set and
//! sp_describe_undeclared_parameters, which ODBC and JDBC ask for before a
//! statement runs (column metadata of a prepared statement, the type of an
//! untyped NULL). Values the engine does not know (source table, updatable)
//! are NULL, or 0 where the column cannot be NULL.
const wire = @import("tds_wire.sig");
const types = @import("tds_types.sig");
const results = @import("tds_result.sig");
const Error = wire.Error;
const Token = types.Token;

/// What a row says about one column or parameter.
pub const Item = struct {
    ordinal: usize,
    name: []const u8,
    column: results.Column,
};

const Shape = enum { bit, tiny, small, int, name, long_name };
const Source = enum {
    null_value,
    zero,
    one,
    ordinal,
    name,
    nullable,
    system_type,
    type_name,
    length,
    precision,
    scale,
    collation,
    tds_type,
    tds_length,
    case_sensitive,
};
const Field = struct { name: []const u8, shape: Shape, source: Source = .null_value };

pub const first_result_set = [_]Field{
    .{ .name = "is_hidden", .shape = .bit, .source = .zero },
    .{ .name = "column_ordinal", .shape = .int, .source = .ordinal },
    .{ .name = "name", .shape = .name, .source = .name },
    .{ .name = "is_nullable", .shape = .bit, .source = .nullable },
    .{ .name = "system_type_id", .shape = .int, .source = .system_type },
    .{ .name = "system_type_name", .shape = .long_name, .source = .type_name },
    .{ .name = "max_length", .shape = .small, .source = .length },
    .{ .name = "precision", .shape = .tiny, .source = .precision },
    .{ .name = "scale", .shape = .tiny, .source = .scale },
    .{ .name = "collation_name", .shape = .name, .source = .collation },
    .{ .name = "user_type_id", .shape = .int },
    .{ .name = "user_type_database", .shape = .name },
    .{ .name = "user_type_schema", .shape = .name },
    .{ .name = "user_type_name", .shape = .name },
    .{ .name = "assembly_qualified_type_name", .shape = .long_name },
    .{ .name = "xml_collection_id", .shape = .int },
    .{ .name = "xml_collection_database", .shape = .name },
    .{ .name = "xml_collection_schema", .shape = .name },
    .{ .name = "xml_collection_name", .shape = .name },
    .{ .name = "is_xml_document", .shape = .bit, .source = .zero },
    .{ .name = "is_case_sensitive", .shape = .bit, .source = .case_sensitive },
    .{ .name = "is_fixed_length_clr_type", .shape = .bit, .source = .zero },
    .{ .name = "source_server", .shape = .name },
    .{ .name = "source_database", .shape = .name },
    .{ .name = "source_schema", .shape = .name },
    .{ .name = "source_table", .shape = .name },
    .{ .name = "source_column", .shape = .name },
    .{ .name = "is_identity_column", .shape = .bit },
    .{ .name = "is_part_of_unique_key", .shape = .bit },
    .{ .name = "is_updateable", .shape = .bit },
    .{ .name = "is_computed_column", .shape = .bit },
    .{ .name = "is_sparse_column_set", .shape = .bit },
    .{ .name = "ordinal_in_order_by_list", .shape = .small },
    .{ .name = "order_by_is_descending", .shape = .small },
    .{ .name = "order_by_list_length", .shape = .small },
    .{ .name = "tds_type_id", .shape = .int, .source = .tds_type },
    .{ .name = "tds_length", .shape = .int, .source = .tds_length },
    .{ .name = "tds_collation_id", .shape = .int },
    .{ .name = "tds_collation_sort_id", .shape = .tiny },
};

pub const undeclared_parameters = [_]Field{
    .{ .name = "parameter_ordinal", .shape = .int, .source = .ordinal },
    .{ .name = "name", .shape = .name, .source = .name },
    .{ .name = "suggested_system_type_id", .shape = .int, .source = .system_type },
    .{ .name = "suggested_system_type_name", .shape = .long_name, .source = .type_name },
    .{ .name = "suggested_max_length", .shape = .small, .source = .length },
    .{ .name = "suggested_precision", .shape = .tiny, .source = .precision },
    .{ .name = "suggested_scale", .shape = .tiny, .source = .scale },
    .{ .name = "suggested_user_type_id", .shape = .int },
    .{ .name = "suggested_user_type_database", .shape = .name },
    .{ .name = "suggested_user_type_schema", .shape = .name },
    .{ .name = "suggested_user_type_name", .shape = .name },
    .{ .name = "suggested_assembly_qualified_type_name", .shape = .long_name },
    .{ .name = "suggested_xml_collection_id", .shape = .int },
    .{ .name = "suggested_xml_collection_database", .shape = .name },
    .{ .name = "suggested_xml_collection_schema", .shape = .name },
    .{ .name = "suggested_xml_collection_name", .shape = .name },
    .{ .name = "suggested_is_xml_document", .shape = .bit, .source = .zero },
    .{ .name = "suggested_is_case_sensitive", .shape = .bit, .source = .case_sensitive },
    .{ .name = "suggested_is_fixed_length_clr_type", .shape = .bit, .source = .zero },
    .{ .name = "suggested_is_input", .shape = .bit, .source = .one },
    .{ .name = "suggested_is_output", .shape = .bit, .source = .zero },
    .{ .name = "formal_parameter_name", .shape = .name },
    .{ .name = "suggested_tds_type_id", .shape = .int, .source = .tds_type },
    .{ .name = "suggested_tds_length", .shape = .int, .source = .tds_length },
};

fn columnOf(shape: Shape) results.Column {
    return switch (shape) {
        .bit => .{ .kind = .bitn, .size = 1 },
        .tiny => .{ .kind = .intn, .size = 1 },
        .small => .{ .kind = .intn, .size = 2 },
        .int => .{ .kind = .intn, .size = 4 },
        .name => .{ .kind = .nvarchar, .size = 128 },
        .long_name => .{ .kind = .nvarchar, .size = 4000 },
    };
}

pub fn metadata(writer: *wire.Writer, fields: []const Field) Error!void {
    try writer.byte(0x81);
    try writer.number(fields.len, 2);
    for (fields) |field| try results.writeColumn(writer, columnOf(field.shape), field.name);
}

const Facts = struct { system: i64, name: []const u8, length: i64, precision: i64 = 0, scale: i64 = 0, tds: i64, tds_length: i64, sized: bool = false, character: bool = false };

fn facts(column: results.Column) Facts {
    return switch (column.kind) {
        .int4 => .{ .system = 56, .name = "int", .length = 4, .precision = 10, .tds = Token.intn, .tds_length = 4 },
        .intn => switch (column.size) {
            1 => .{ .system = 48, .name = "tinyint", .length = 1, .precision = 3, .tds = Token.intn, .tds_length = 1 },
            2 => .{ .system = 52, .name = "smallint", .length = 2, .precision = 5, .tds = Token.intn, .tds_length = 2 },
            4 => .{ .system = 56, .name = "int", .length = 4, .precision = 10, .tds = Token.intn, .tds_length = 4 },
            else => .{ .system = 127, .name = "bigint", .length = 8, .precision = 19, .tds = Token.intn, .tds_length = 8 },
        },
        .bitn => .{ .system = 104, .name = "bit", .length = 1, .precision = 1, .tds = Token.bitn, .tds_length = 1 },
        .fltn => if (column.size == 4)
            .{ .system = 59, .name = "real", .length = 4, .precision = 24, .tds = Token.fltn, .tds_length = 4 }
        else
            .{ .system = 62, .name = "float", .length = 8, .precision = 53, .tds = Token.fltn, .tds_length = 8 },
        .decimaln => .{ .system = 108, .name = "numeric", .length = 17, .precision = column.precision, .scale = column.scale, .tds = Token.numericn, .tds_length = 17, .sized = true },
        .moneyn => if (column.size == 4)
            .{ .system = 122, .name = "smallmoney", .length = 4, .precision = 10, .scale = 4, .tds = Token.moneyn, .tds_length = 4 }
        else
            .{ .system = 60, .name = "money", .length = 8, .precision = 19, .scale = 4, .tds = Token.moneyn, .tds_length = 8 },
        .daten => .{ .system = 40, .name = "date", .length = 3, .precision = 10, .tds = Token.date, .tds_length = 3 },
        .timen => .{ .system = 41, .name = "time", .length = 5, .precision = @as(i64, 8) + column.scale + @intFromBool(column.scale != 0), .scale = column.scale, .tds = Token.time, .tds_length = 5, .sized = true },
        .datetimn => if (column.size == 4)
            .{ .system = 58, .name = "smalldatetime", .length = 4, .precision = 16, .tds = Token.datetimn, .tds_length = 4 }
        else
            .{ .system = 61, .name = "datetime", .length = 8, .precision = 23, .scale = 3, .tds = Token.datetimn, .tds_length = 8 },
        .datetime2n => .{ .system = 42, .name = "datetime2", .length = 8, .precision = @as(i64, 19) + column.scale + @intFromBool(column.scale != 0), .scale = column.scale, .tds = Token.datetime2, .tds_length = 8, .sized = true },
        .datetimeoffsetn => .{ .system = 43, .name = "datetimeoffset", .length = 10, .precision = @as(i64, 26) + column.scale + @intFromBool(column.scale != 0), .scale = column.scale, .tds = Token.datetimeoffset, .tds_length = 10, .sized = true },
        .guid => .{ .system = 36, .name = "uniqueidentifier", .length = 16, .tds = Token.guid, .tds_length = 16 },
        .varbinary_max => .{ .system = 165, .name = "varbinary", .length = -1, .tds = Token.varbinary, .tds_length = 65535, .sized = true },
        .varbinary => .{ .system = 165, .name = "varbinary", .length = column.size, .tds = Token.varbinary, .tds_length = column.size, .sized = true },
        .binary => .{ .system = 173, .name = "binary", .length = column.size, .tds = Token.binary, .tds_length = column.size, .sized = true },
        .varchar => .{ .system = 167, .name = "varchar", .length = column.size, .tds = Token.varchar, .tds_length = column.size, .sized = true, .character = true },
        .char => .{ .system = 175, .name = "char", .length = column.size, .tds = Token.char, .tds_length = column.size, .sized = true, .character = true },
        .nvarchar => .{ .system = 231, .name = "nvarchar", .length = @as(i64, column.size) * 2, .tds = Token.nvarchar, .tds_length = @as(i64, column.size) * 2, .sized = true, .character = true },
        .nchar => .{ .system = 239, .name = "nchar", .length = @as(i64, column.size) * 2, .tds = Token.nchar, .tds_length = @as(i64, column.size) * 2, .sized = true, .character = true },
        .nvarchar_max => .{ .system = 231, .name = "nvarchar", .length = -1, .tds = Token.nvarchar, .tds_length = 65535, .sized = true, .character = true },
    };
}

/// The column a value of the engine type `oid` would be: what is suggested
/// for an undeclared parameter.
pub fn columnOfOid(oid: u32) results.Column {
    return switch (oid) {
        16 => .{ .kind = .bitn, .size = 1 },
        20, 26 => .{ .kind = .intn, .size = 8 },
        21 => .{ .kind = .intn, .size = 2 },
        23 => .{ .kind = .intn, .size = 4 },
        700 => .{ .kind = .fltn, .size = 4 },
        701 => .{ .kind = .fltn, .size = 8 },
        // The engine infers a type, not a precision: the widest DECIMAL
        // with room for both sides.
        1700 => .{ .kind = .decimaln, .precision = 38, .scale = 19 },
        790 => .{ .kind = .moneyn, .size = 8 },
        1082 => .{ .kind = .daten },
        1083 => .{ .kind = .timen, .scale = 6 },
        1114 => .{ .kind = .datetime2n, .scale = 6 },
        1184 => .{ .kind = .datetimeoffsetn, .scale = 6 },
        2950 => .{ .kind = .guid },
        17 => .{ .kind = .varbinary_max },
        else => .{ .kind = .nvarchar, .size = 4000 },
    };
}

fn typeName(column: results.Column, fact: Facts, out: []u8) Error![]const u8 {
    var used: usize = 0;
    try wire.append(out, &used, fact.name);
    if (!fact.sized) return out[0..used];
    try wire.append(out, &used, "(");
    switch (column.kind) {
        .decimaln => {
            try wire.appendNumber(out, &used, column.precision);
            try wire.append(out, &used, ",");
            try wire.appendNumber(out, &used, column.scale);
        },
        .timen, .datetime2n, .datetimeoffsetn => try wire.appendNumber(out, &used, column.scale),
        .varbinary_max, .nvarchar_max => try wire.append(out, &used, "max"),
        else => try wire.appendNumber(out, &used, column.size),
    }
    try wire.append(out, &used, ")");
    return out[0..used];
}

pub fn row(writer: *wire.Writer, fields: []const Field, item: Item) Error!void {
    var buffer: [64]u8 = undefined;
    const fact = facts(item.column);
    const name = try typeName(item.column, fact, &buffer);
    try writer.byte(0xd1);
    for (fields) |field| {
        const column = columnOf(field.shape);
        const number: i64 = switch (field.source) {
            .zero => 0,
            .one => 1,
            .ordinal => @intCast(item.ordinal),
            .nullable => @intFromBool(item.column.nullable),
            .system_type => fact.system,
            .length => fact.length,
            .precision => fact.precision,
            .scale => fact.scale,
            .tds_type => fact.tds,
            .tds_length => fact.tds_length,
            // The engine compares text as it is stored.
            .case_sensitive => @intFromBool(fact.character),
            .name => {
                if (item.name.len == 0) try results.writeNull(writer, column) else try results.writeText(writer, column, item.name, .{ .version = 0 });
                continue;
            },
            .type_name => {
                try results.writeText(writer, column, name, .{ .version = 0 });
                continue;
            },
            .collation => {
                if (fact.character) try results.writeText(writer, column, "SQL_Latin1_General_CP1_CI_AS", .{ .version = 0 }) else try results.writeNull(writer, column);
                continue;
            },
            .null_value => {
                try results.writeNull(writer, column);
                continue;
            },
        };
        try results.writeInteger(writer, column, number);
    }
}
