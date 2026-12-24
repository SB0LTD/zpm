//! Allocator-free PostgreSQL ACL display for virtual catalog results.
const std = @import("std");
const types = @import("types.sig");
const array = @import("array.sig");

/// aclitem letters in ACL_ALL_RIGHTS_STR order (AclMode bit i is letter
/// i) and convert_aclright_to_string's names for them (aclexplode).
pub const letters = "arwdDxtXUCTcsAm";
pub const letter_names = [_][]const u8{ "INSERT", "SELECT", "UPDATE", "DELETE", "TRUNCATE", "REFERENCES", "TRIGGER", "EXECUTE", "USAGE", "CREATE", "TEMPORARY", "CONNECT", "SET", "ALTER SYSTEM", "MAINTAIN" };

/// One aclitem's text `grantee=privileges/grantor` split into its parts
/// (role names still in their quoted output form; grantee empty: PUBLIC).
pub const Item = struct { grantee: []const u8, privileges: []const u8, grantor: []const u8 };

pub fn splitItem(text: []const u8) ?Item {
    var quoted = false;
    var equals: ?usize = null;
    var slash: ?usize = null;
    for (text, 0..) |c, at| {
        if (c == '"') quoted = !quoted;
        if (quoted) continue;
        if (c == '=' and equals == null) equals = at;
        if (c == '/' and equals != null) slash = at;
    }
    const eq = equals orelse return null;
    const sl = slash orelse return null;
    return .{ .grantee = text[0..eq], .privileges = text[eq + 1 .. sl], .grantor = text[sl + 1 ..] };
}

/// A role name as aclitemout wrote it (putid): quotes removed, `""`
/// read as one quote. Null when longer than `out`.
pub fn roleName(raw: []const u8, out: []u8) ?[]const u8 {
    if (raw.len < 2 or raw[0] != '"' or raw[raw.len - 1] != '"') {
        if (raw.len > out.len) return null;
        @memcpy(out[0..raw.len], raw);
        return out[0..raw.len];
    }
    var used: usize = 0;
    var at: usize = 1;
    while (at + 1 < raw.len) : (at += 1) {
        if (used == out.len) return null;
        out[used] = raw[at];
        used += 1;
        if (raw[at] == '"' and at + 2 < raw.len and raw[at + 1] == '"') at += 1;
    }
    return out[0..used];
}

/// makeaclitem's privilege list (convert_any_priv_string over
/// any_priv_map): comma-separated, case-insensitive, blanks trimmed.
/// Null for an unknown name (`bad` gets it).
pub fn privilegeMask(text: []const u8, bad: *[]const u8) ?u32 {
    const names = [_][]const u8{ "SELECT", "INSERT", "UPDATE", "DELETE", "TRUNCATE", "REFERENCES", "TRIGGER", "EXECUTE", "USAGE", "CREATE", "TEMP", "TEMPORARY", "CONNECT", "SET", "ALTER SYSTEM", "MAINTAIN" };
    const bits = [_]u5{ 1, 0, 2, 3, 4, 5, 6, 7, 8, 9, 10, 10, 11, 12, 13, 14 };
    var mask: u32 = 0;
    var rest = text;
    while (true) {
        const comma = std.mem.indexOfScalar(u8, rest, ',');
        const chunk = std.mem.trim(u8, rest[0 .. comma orelse rest.len], " \t\n\r\x0b\x0c");
        const found = for (names, bits) |name, bit| {
            if (std.ascii.eqlIgnoreCase(chunk, name)) break bit;
        } else {
            bad.* = chunk;
            return null;
        };
        mask |= @as(u32, 1) << found;
        rest = rest[(comma orelse break) + 1 ..];
    }
    return mask;
}

/// Writes `grantee=privileges/grantor` with aclitemout's quoting.
pub fn itemText(out: []u8, grantee: []const u8, privileges: []const u8, grantor: []const u8) types.Error![]const u8 {
    var output: Output = .{ .buffer = out };
    try output.item(grantee, privileges, grantor);
    return out[0..output.len];
}

const Output = struct {
    buffer: []u8,
    len: usize = 0,

    fn bytes(out: *Output, value: []const u8) types.Error!void {
        if (value.len > out.buffer.len - out.len) return error.TextCapacity;
        @memcpy(out.buffer[out.len..][0..value.len], value);
        out.len += value.len;
    }

    fn item(out: *Output, grantee: []const u8, privileges: []const u8, grantor: []const u8) types.Error!void {
        try out.identifier(grantee);
        try out.bytes("=");
        try out.bytes(privileges);
        try out.bytes("/");
        try out.identifier(grantor);
    }

    fn identifier(out: *Output, name: []const u8) types.Error!void {
        for (name) |c| {
            if (std.ascii.isAlphanumeric(c) or c == '_') continue;
            try out.bytes("\"");
            for (name) |part| {
                if (part == '"') try out.bytes("\"");
                try out.bytes(&.{part});
            }
            return out.bytes("\"");
        }
        try out.bytes(name);
    }
};

pub fn Acl(comptime V: type) type {
    return struct {
        const Writer = V.Arrays.Writer;

        /// allocacl: an ACL is one-dimensional even with no items (an
        /// object every privilege was revoked from), so array_length(acl,
        /// 1) is 0 there (psql's "(none)").
        fn shapeFor(count: u32) array.Shape {
            var shape: array.Shape = .{ .element = .aclitem, .ndim = 1 };
            shape.dims[0] = count;
            return shape;
        }

        pub fn begin(out: *V.Text, count: u32) types.Error!Writer {
            return Writer.begin(out, &shapeFor(count));
        }

        pub fn append(writer: *Writer, grantee: []const u8, privileges: []const u8, grantor: []const u8) types.Error!void {
            var item: V.Text = .{};
            var output: Output = .{ .buffer = &item.bytes };
            try output.item(grantee, privileges, grantor);
            item.len = output.len;
            try writer.append(&.{ .text = item });
        }

        /// The catalog uses the same typed array layout with a variable
        /// backing span. No role bytes are clipped to an inline cell.
        pub const CatalogWriter = struct {
            out: Output,
            values: ?*types.ValueBytes,

            pub fn start(inline_buffer: []u8, values: ?*types.ValueBytes, count: u32) types.Error!CatalogWriter {
                const arena = if (comptime V.Text.inline_capacity >= @sizeOf(usize)) values else null;
                const space = if (arena) |backing| backing.available() else inline_buffer;
                return .{
                    .out = .{ .buffer = space, .len = try V.Arrays.writeHeader(space, &shapeFor(count)) },
                    .values = arena,
                };
            }

            pub fn add(self: *CatalogWriter, grantee: []const u8, privileges: []const u8, grantor: []const u8) types.Error!void {
                const begin_item = self.out.len;
                try self.out.bytes(&.{ 1, 0, 0 });
                try self.out.item(grantee, privileges, grantor);
                const len = self.out.len - begin_item - 3;
                if (len > 0xffff) return error.TextCapacity;
                std.mem.writeInt(u16, self.out.buffer[begin_item + 1 ..][0..2], @intCast(len), .little);
            }

            pub fn finish(self: *CatalogWriter) V.Cell {
                if (self.out.len > V.Text.inline_capacity) self.values.?.used += self.out.len;
                return .{ .array = V.Text.fromValueBytes(self.out.buffer[0..self.out.len]) };
            }
        };

        pub fn catalogOwner(owner: []const u8, privileges: []const u8, values: ?*types.ValueBytes) types.Error!V.Cell {
            return catalogDefaults(owner, privileges, null, values);
        }

        pub fn catalogDefaults(owner: []const u8, privileges: []const u8, public: ?[]const u8, values: ?*types.ValueBytes) types.Error!V.Cell {
            var inline_buffer: [V.Text.inline_capacity]u8 = undefined;
            var writer = try CatalogWriter.start(&inline_buffer, values, if (public == null) 1 else 2);
            if (public) |rights| try writer.add("", rights, owner);
            try writer.add(owner, privileges, owner);
            return writer.finish();
        }

        pub fn ownerOnly(owner: []const u8, privileges: []const u8) types.Error!V.Cell {
            var out: V.Text = .{};
            var writer = try begin(&out, 1);
            try append(&writer, owner, privileges, owner);
            return .{ .array = out };
        }

        /// The owner's entry, then one role's (granted by the owner).
        pub fn ownerAndRole(owner: []const u8, privileges: []const u8, role: []const u8, role_privileges: []const u8) types.Error!V.Cell {
            var out: V.Text = .{};
            var writer = try begin(&out, 2);
            try append(&writer, owner, privileges, owner);
            try append(&writer, role, role_privileges, owner);
            return .{ .array = out };
        }

        pub fn ownerAndPublic(owner: []const u8, privileges: []const u8, public: []const u8) types.Error!V.Cell {
            var out: V.Text = .{};
            var writer = try begin(&out, 2);
            try append(&writer, owner, privileges, owner);
            try append(&writer, "", public, owner);
            return .{ .array = out };
        }

        pub fn publicAndOwner(owner: []const u8, privileges: []const u8, public: []const u8) types.Error!V.Cell {
            var out: V.Text = .{};
            var writer = try begin(&out, 2);
            try append(&writer, "", public, owner);
            try append(&writer, owner, privileges, owner);
            return .{ .array = out };
        }

        pub fn empty() types.Error!V.Cell {
            var out: V.Text = .{};
            _ = try begin(&out, 0);
            return .{ .array = out };
        }
    };
}
