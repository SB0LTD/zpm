//! Register the two halves of a scoped loopback TCP connection by cookie.
const bpf = @import("platform/bpf_socket_context.sig");
const std = @import("std");

inline fn mappedLoopback(address: *const [4]u32) bool {
    return address[0] == 0 and address[1] == 0 and
        address[2] == std.mem.nativeToBig(u32, 0x0000ffff) and address[3] == std.mem.nativeToBig(u32, 0x7f000001);
}

export fn register(ctx: *bpf.SockOps) i32 {
    const active = 4;
    const passive = 5;
    const state = 10;
    const op = ctx.op;
    if (op != active and op != passive and op != state) return bpf.pass;
    switch (ctx.ends.family) {
        2 => {
            const loopback = std.mem.nativeToBig(u32, 0x7f000001);
            if (ctx.ends.local_ip4 != loopback or ctx.ends.remote_ip4 != loopback) return bpf.pass;
        },
        // Java normally uses a dual-stack socket even for the literal
        // 127.0.0.1. Admit only its IPv4-mapped loopback endpoints.
        10 => if (!mappedLoopback(&ctx.ends.local_ip6) or !mappedLoopback(&ctx.ends.remote_ip6)) return bpf.pass,
        else => return bpf.pass,
    }
    if (bpf.helper(fn (*bpf.SockOps) callconv(.c) u64, 122)(ctx) != bpf.resource(.namespace)) return bpf.pass;
    const local = ctx.ends.local_port;
    const remote = @byteSwap(ctx.ends.remote_port);
    const service = bpf.resource(.service);
    const backend = local == service;
    if (backend == (remote == service) or (op == active and backend) or (op == passive and !backend)) return bpf.pass;
    const port = if (backend) remote else local;
    const flow = bpf.lookup(bpf.Flow, .flows, port) orelse return bpf.pass;
    const cookie = bpf.helper(fn (*bpf.SockOps) callconv(.c) u64, 46)(ctx);
    if (cookie == 0) return bpf.pass;
    if (op == state) {
        if (ctx.args[1] != 1) {
            const live = if (backend) &flow.backend else &flow.client;
            _ = @cmpxchgStrong(u64, live, cookie, 0, .seq_cst, .seq_cst);
        }
        return bpf.pass;
    }

    const sock = ctx.sk orelse return bpf.pass;
    const send = ctx.snd_nxt;
    const recv = ctx.rcv_nxt;
    const peer = if (backend) bpf.load(&flow.client) else 0;
    if (backend and (peer == 0 or flow.client_snd != recv or flow.client_rcv != send)) return bpf.pass;
    if (bpf.identity(sock, &.{ .own = cookie, .peer = peer }, 1) == null) return bpf.pass;
    if (bpf.helper(fn (*bpf.SockOps, i32) callconv(.c) i64, 59)(ctx, 4) != 0) return bpf.pass;
    if (bpf.helper(fn (*bpf.SockOps, usize, *const u64, u64) callconv(.c) i64, 70)(
        ctx, bpf.resource(.sockets), &cookie, 1,
    ) != 0) return bpf.pass;

    if (backend) {
        if (bpf.load(&flow.client) == peer)
            bpf.store(&flow.backend, cookie);
    } else {
        bpf.store(&flow.client, 0);
        bpf.store(&flow.backend, 0);
        bpf.store(&flow.ordered_backend, 0);
        bpf.store(&flow.cursor.word, 0);
        bpf.store(&flow.direct, 0);
        flow.client_snd = send;
        flow.client_rcv = recv;
        bpf.store(&flow.client, cookie);
    }
    return bpf.pass;
}
