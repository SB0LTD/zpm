//! What the instructions of arm32_vector.sig do, for the simulated ARM of testing32.sig: as those of
//! ARM64 with the same name (arm64_vector_sim.sig), and here the few that are different.

const std = @import("std");
const table = @import("arm32_vector.sig");
const v64 = @import("arm64_vector.sig");
const sim64 = @import("arm64_vector_sim.sig");
const R = sim64.R;

fn byte(x: u64, k: u64) u64 {
    return (x >> @intCast(8 * k)) & 0xff;
}

pub fn run(i: i64, n: u32, x: [3]R) sim64.Error!R {
    if (!table.known(i)) return error.Unsupported;
    if (table.twin(i)) |t| return sim64.run(t, n, x);
    const name = table.rowOf(i).name;
    const eql = std.mem.eql;
    if (eql(u8, name, "pair")) return .{ (x[0][0] & 0xffff_ffff) | (x[1][0] << 32), 0 };
    if (eql(u8, name, "zip")) {
        const bits = table.shapeOf(i).bits();
        const mask = (@as(u64, 1) << @intCast(bits)) - 1;
        const half = 32 / bits;
        var r: R = .{ 0, 0 };
        for (0..2 * half) |k| {
            const from: u6 = @intCast(k * bits);
            const to: u6 = @intCast(2 * (k % half) * bits);
            r[k / half] |= ((x[0][0] >> from) & mask) << to;
            r[k / half] |= ((x[1][0] >> from) & mask) << @intCast(to + bits);
        }
        return r;
    }
    if (std.mem.startsWith(u8, name, "tb")) {
        const keeps = name[2] == 'x';
        const t = x[@intFromBool(keeps)];
        const at = x[@as(usize, 1) + @intFromBool(keeps)][0];
        const size: u64 = if (name[3] == '1') 8 else 16;
        var r: u64 = 0;
        for (0..8) |k| {
            const j = byte(at, k);
            const y = if (j < size) byte(t[@intCast(j / 8)], j % 8) else if (keeps) byte(x[0][0], k) else 0;
            r |= y << @intCast(8 * k);
        }
        return .{ r, 0 };
    }
    if (eql(u8, name, "sha1h")) return .{ (try sim64.run(v64.find("sha1h.s").?, 0, x))[0] & 0xffff_ffff, 0 };
    // sha1c, sha1p, sha1m
    var buf: [8]u8 = undefined;
    const same = std.fmt.bufPrint(&buf, "{s}.4s", .{name}) catch return error.Unsupported;
    return sim64.run(v64.find(same) orelse return error.Unsupported, 0, .{ x[0], .{ x[1][0] & 0xffff_ffff, 0 }, x[2] });
}
