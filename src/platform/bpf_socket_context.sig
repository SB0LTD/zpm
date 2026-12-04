//! Linux BPF socket contexts and helpers shared by the local read programs.
pub const Flow = @import("tcp_local_flow.sig").Flow;

pub const Endpoints = extern struct {
    family: u32,
    remote_ip4: u32,
    local_ip4: u32,
    remote_ip6: [4]u32,
    local_ip6: [4]u32,
    remote_port: u32,
    local_port: u32,
};

pub const SockOps = extern struct {
    op: u32,
    args: [4]u32,
    ends: Endpoints,
    is_fullsock: u32,
    snd_cwnd: u32,
    srtt_us: u32,
    bpf_sock_ops_cb_flags: u32,
    state: u32,
    rtt_min: u32,
    snd_ssthresh: u32,
    rcv_nxt: u32,
    snd_nxt: u32,
    stats: [76]u8,
    sk: ?*anyopaque,
};

pub const Message = extern struct {
    data: usize,
    data_end: usize,
    ends: Endpoints,
    size: u32,
    sk: ?*anyopaque,
};

pub const Identity = extern struct { own: u64, peer: u64 };
pub const Match = extern struct { cookie: u64, ticket: u64, sequence: u64, key: u32 };

// Distinct 64-bit constants in the encoded instructions. The privileged
// launcher substitutes the matching fd before asking Linux to verify a program.
pub const Resource = enum {
    sockets,
    flows,
    storage,
    arena,
    service,
    namespace,
    stage,
    scratch,

    pub fn operand(self: Resource) u64 {
        return 0x7067_666c_6f77_0100 + @as(u64, @intFromEnum(self));
    }
};

pub inline fn resource(comptime kind: Resource) usize {
    const constant = comptime @import("std").fmt.comptimePrint("{d}", .{kind.operand()});
    return asm volatile ("%[result] = " ++ constant ++ " ll" : [result] "=r" (-> usize));
}

pub inline fn helper(comptime Function: type, comptime id: u32) *align(1) const Function {
    return @ptrFromInt(id);
}

pub inline fn lookup(comptime Result: type, comptime map: Resource, key: u32) ?*Result {
    var stack_key: u32 = undefined;
    @as(*volatile u32, &stack_key).* = key;
    return helper(fn (usize, *const u32) callconv(.c) ?*Result, 1)(resource(map), &stack_key);
}

pub inline fn identity(sock: *anyopaque, initial: ?*const Identity, flags: u64) ?*Identity {
    return helper(fn (usize, *anyopaque, ?*const Identity, u64) callconv(.c) ?*Identity, 107)(
        resource(.storage), sock, initial, flags,
    );
}

// The host enables this BPF program on x86-64, where aligned loads and
// stores have acquire and release ordering. Keep the compiler accesses
// explicit so the bytecode uses the corresponding BPF memory operations.
pub inline fn load(address: *const u64) u64 {
    const memory: *const volatile u64 = address;
    return memory.*;
}

pub inline fn store(address: *u64, value: u64) void {
    const memory: *volatile u64 = address;
    memory.* = value;
}

pub const pass = 1;
pub const drop = 0;

comptime {
    if (@offsetOf(SockOps, "sk") != 184 or @offsetOf(Message, "sk") != 72)
        @compileError("Unexpected Linux BPF socket context");
}
