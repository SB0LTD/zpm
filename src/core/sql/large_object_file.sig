//! Caller-provided file streams for SQL large-object transfers.
const Error = @import("types.sig").Error;

pub const Operation = enum { import_file, export_file };

/// A handle belongs to one transfer and must be closed exactly once.
pub const Access = struct {
    open: *const fn (path: []const u8, write: bool) Error!usize,
    read: *const fn (handle: usize, output: []u8) Error!usize,
    write: *const fn (handle: usize, input: []const u8) Error!void,
    close: *const fn (handle: usize) Error!void,
    /// What only some streams offer; null: none of it.
    more: ?*const More = null,

    /// The length of a file just opened for reading, and the directory
    /// the relative paths of `open` start from.
    pub const More = struct {
        /// COPY FROM's bytes_total.
        size: ?*const fn (handle: usize) Error!u64 = null,
        /// pg_stat_file: one path, symbolic links followed.
        status: ?*const fn (path: []const u8) Error!Status = null,
        /// pg_ls_dir and its kin: every entry of a directory (`.` and `..`
        /// too) in the system's order.
        list: ?*const fn (path: []const u8, visit: Visit) Error!void = null,
    };

    /// PostgreSQL-epoch microseconds; null: the system does not tell.
    pub const Status = struct {
        directory: bool = false,
        regular: bool = false,
        size: u64 = 0,
        accessed_us: ?i64 = null,
        modified_us: ?i64 = null,
        changed_us: ?i64 = null,
        created_us: ?i64 = null,
    };

    /// Receives directory entries; false ends the listing.
    pub const Visit = struct {
        context: *anyopaque,
        each: *const fn (context: *anyopaque, name: []const u8) Error!bool,
    };

    pub fn size(self: *const Access, handle: usize) Error!?u64 {
        const more = self.more orelse return null;
        return if (more.size) |tell| try tell(handle) else null;
    }

    pub fn native(comptime Stream: type) Access {
        const Adapter = struct {
            fn open(path: []const u8, writing: bool) Error!usize {
                return Stream.open(path, writing) catch |err| return fileError(err);
            }

            fn read(handle: usize, output: []u8) Error!usize {
                return Stream.read(handle, output) catch |err| return fileError(err);
            }

            fn write(handle: usize, input: []const u8) Error!void {
                Stream.write(handle, input) catch |err| return fileError(err);
            }

            fn close(handle: usize) Error!void {
                Stream.close(handle) catch |err| return fileError(err);
            }

            fn sizeOf(handle: usize) Error!u64 {
                return Stream.size(handle) catch |err| return fileError(err);
            }

            fn statusOf(path: []const u8) Error!Status {
                const found = Stream.status(path) catch |err| return fileError(err);
                return .{
                    .directory = found.directory, .regular = found.regular, .size = found.size,
                    .accessed_us = postgresEpoch(found.accessed_us), .modified_us = postgresEpoch(found.modified_us),
                    .changed_us = postgresEpoch(found.changed_us), .created_us = postgresEpoch(found.created_us),
                };
            }

            fn listOf(path: []const u8, visit: Visit) Error!void {
                // The visitor's own error passes through unchanged.
                const Walk = struct {
                    visit: Visit,
                    failure: ?Error = null,
                    fn each(walk: *@This(), name: []const u8) anyerror!bool {
                        return walk.visit.each(walk.visit.context, name) catch |err| {
                            walk.failure = err;
                            return false;
                        };
                    }
                };
                var walk: Walk = .{ .visit = visit };
                Stream.list(path, &walk, &Walk.each) catch |err| return fileError(err);
                if (walk.failure) |err| return err;
            }

            const more: More = .{
                .size = if (@hasDecl(Stream, "size")) &sizeOf else null,
                .status = if (@hasDecl(Stream, "status")) &statusOf else null,
                .list = if (@hasDecl(Stream, "list")) &listOf else null,
            };
        };
        return .{ .open = &Adapter.open, .read = &Adapter.read, .write = &Adapter.write, .close = &Adapter.close, .more = &Adapter.more };
    }
};

fn postgresEpoch(unix_us: ?i64) ?i64 {
    return (unix_us orelse return null) -| 946684800 * 1000000;
}

fn fileError(err: anyerror) Error {
    return switch (err) {
        error.FileNotFound => error.UndefinedFile,
        error.FilePermissionDenied => error.InsufficientPrivilege,
        error.NotRegularFile => error.WrongObjectType,
        error.InvalidPath => error.InvalidParameterValue,
        error.PathTooLong => error.NameCapacity,
        error.UnsupportedPlatform => error.UnsupportedStatement,
        else => error.FileAccessFailure,
    };
}
