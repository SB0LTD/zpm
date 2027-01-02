//! Says what the graphics chip of this Mac can do for the engines.
const std = @import("std");
const objc = @import("objc");
const send = objc.send;

const Size = extern struct { w: usize, h: usize, d: usize };

const kernels = [_]struct { name: [:0]const u8, source: [:0]const u8 }{
    .{ .name = "plain", .source =
    \\#include <metal_stdlib>
    \\using namespace metal;
    \\kernel void f(device uint* a [[buffer(0)]], constant ulong* p [[buffer(1)]], uint i [[thread_position_in_grid]], uint w [[threads_per_simdgroup]]) { a[i] = w + uint(p[0] != 0); }
    },
    .{ .name = "address", .source =
    \\#include <metal_stdlib>
    \\using namespace metal;
    \\kernel void f(device uint* a [[buffer(0)]], constant ulong* p [[buffer(1)]], uint i [[thread_position_in_grid]]) { *(device uint*)(p[0] + ulong(i) * 4) = i * 3 + 1; }
    },
    .{ .name = "bfloat", .source =
    \\#include <metal_stdlib>
    \\using namespace metal;
    \\kernel void f(device uint* a [[buffer(0)]], constant ulong* p [[buffer(1)]], uint i [[thread_position_in_grid]]) { a[i] = uint(float(as_type<bfloat>(ushort(0x4040)))); }
    },
    .{ .name = "matrix", .source =
    \\#include <metal_stdlib>
    \\#include <metal_simdgroup_matrix>
    \\using namespace metal;
    \\kernel void f(device uint* a [[buffer(0)]], constant ulong* p [[buffer(1)]], uint i [[thread_position_in_grid]], uint l [[thread_index_in_simdgroup]]) { simdgroup_float8x8 x = make_filled_simdgroup_matrix<float, 8, 8>(1.0f); threadgroup_barrier(mem_flags::mem_none); simdgroup_float8x8 y = x * x; (void)y; a[i] = uint(simd_sum(1u)) + uint(simd_shuffle(l, ushort(0))); }
    },
};

pub fn main() !void {
    const pool = objc.Pool.open();
    defer pool.close();
    if (!objc.framework("Metal")) return error.NoMetal;
    const create = objc.symbol(*const fn () callconv(.c) objc.Id, "MTLCreateSystemDefaultDevice") orelse return error.NoMetal;
    const device = create() orelse return error.NoDevice;
    var room: [512]u8 = undefined;
    std.debug.print("name {s}\n", .{objc.utf8(send(objc.Id, device, "name", .{}), &room) orelse "?"});
    inline for (.{ 1001, 1002, 1003, 1004, 1005, 1006, 1007, 1008, 1009, 1010, 2002, 3003, 5001, 5002 }) |f|
        std.debug.print("family {d}: {d}\n", .{ f, send(objc.Bool, device, "supportsFamily:", .{@as(isize, f)}) });
    std.debug.print("threadgroup memory {d}, longest buffer {d}, working set {d}, unified {d}\n", .{
        send(usize, device, "maxThreadgroupMemoryLength", .{}),
        send(usize, device, "maxBufferLength", .{}),
        send(u64, device, "recommendedMaxWorkingSetSize", .{}),
        send(objc.Bool, device, "hasUnifiedMemory", .{}),
    });
    const queue = send(objc.Id, device, "newCommandQueue", .{});
    const a = send(objc.Id, device, "newBufferWithLength:options:", .{ @as(usize, 4096), @as(usize, 0) });
    const b = send(objc.Id, device, "newBufferWithLength:options:", .{ @as(usize, 4096), @as(usize, 0) });
    const known = send(objc.Bool, b, "respondsToSelector:", .{objc.selector("gpuAddress")}) != 0;
    const address = if (known) send(u64, b, "gpuAddress", .{}) else 0;
    std.debug.print("address {x}\n", .{address});
    for (kernels) |k| {
        var err: objc.Id = null;
        const library = send(objc.Id, device, "newLibraryWithSource:options:error:", .{ objc.string(k.source), @as(objc.Id, null), &err }) orelse {
            std.debug.print("{s}: does not compile: {s}\n", .{ k.name, objc.utf8(send(objc.Id, err, "localizedDescription", .{}), &room) orelse "?" });
            continue;
        };
        const function = send(objc.Id, library, "newFunctionWithName:", .{objc.string("f")});
        const pipe = send(objc.Id, device, "newComputePipelineStateWithFunction:error:", .{ function, &err }) orelse {
            std.debug.print("{s}: no pipeline: {s}\n", .{ k.name, objc.utf8(send(objc.Id, err, "localizedDescription", .{}), &room) orelse "?" });
            continue;
        };
        const commands = send(objc.Id, queue, "commandBuffer", .{});
        const coder = send(objc.Id, commands, "computeCommandEncoder", .{});
        send(void, coder, "setComputePipelineState:", .{pipe});
        send(void, coder, "setBuffer:offset:atIndex:", .{ a, @as(usize, 0), @as(usize, 0) });
        send(void, coder, "setBytes:length:atIndex:", .{ @as(*const anyopaque, &address), @as(usize, 8), @as(usize, 1) });
        send(void, coder, "useResource:usage:", .{ b, @as(usize, 3) });
        send(void, coder, "dispatchThreadgroups:threadsPerThreadgroup:", .{ Size{ .w = 2, .h = 1, .d = 1 }, Size{ .w = 64, .h = 1, .d = 1 } });
        send(void, coder, "endEncoding", .{});
        send(void, commands, "commit", .{});
        send(void, commands, "waitUntilCompleted", .{});
        const x = @as([*]const u32, @ptrCast(@alignCast(send(objc.Id, a, "contents", .{}).?)));
        const y = @as([*]const u32, @ptrCast(@alignCast(send(objc.Id, b, "contents", .{}).?)));
        std.debug.print("{s}: state {d}, width {d}, most {d}, shared {any}, by address {any}\n", .{ k.name, send(usize, commands, "status", .{}), send(usize, pipe, "threadExecutionWidth", .{}), send(usize, pipe, "maxTotalThreadsPerThreadgroup", .{}), x[0..4].*, y[0..4].* });
    }
}
