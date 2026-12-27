//! A PyTorch file as the loader of ../voices/hand.sig wants one: the same
//! table of names, shapes and places that a safetensors file gives.
const pth = @import("../pth.sig");
const gen = @import("image_gen");
const hand = @import("../voices/hand.sig");
const wrong = gen.weights.wrong;
pub const Error = hand.Error;

/// About 6 MB for its reader, needed only while a file is opened.
var reader: pth.File = undefined;

/// The bytes stay where they are as long as `out` is used. The two last
/// sides of a picture's filter count as one: [out][in][place].
pub fn open(bytes: []const u8, out: *hand.File) Error!void {
    reader.open(bytes) catch |err| return wrong("the table of names: {t}", .{err});
    var n: usize = 0;
    for (reader.tensors[0..reader.count]) |*t| {
        if (t.turned) return wrong("{s} lies columns first", .{t.name});
        if (n == out.storage.len) return wrong("more than {d} tensors", .{n});
        const picture = t.dims == 4;
        out.storage[n] = .{
            .name = t.name,
            .dtype = switch (t.kind) {
                .f32 => .f32,
                .f16 => .f16,
                .bf16 => .bf16,
                // (counts of how long it was taught)
                .f64, .i32, .i64 => continue,
            },
            .offset = @intFromPtr(t.bytes.ptr) - @intFromPtr(bytes.ptr),
            .size = @intCast(t.values),
            .byte_size = t.bytes.len,
            .n_dims = if (picture) 3 else @intCast(t.dims),
        };
        const shape = &out.storage[n].shape;
        for (shape[0..@min(4, shape.len)], t.shape) |*s, x| s.* = @intCast(x);
        if (picture) {
            shape[2] *= shape[3];
            shape[3] = 1;
        }
        n += 1;
    }
    out.index = .{
        .file = .{ .base = bytes.ptr, .file_size = bytes.len, .header_size = 0, .data_offset = 0 },
        .tensors = out.storage[0..n],
    };
}
/// What the file opened last names under "sr"; 0: nothing.
pub fn rate() u32 {
    return reader.rate;
}
