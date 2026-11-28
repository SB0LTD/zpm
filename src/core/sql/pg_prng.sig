//! PostgreSQL's pseudo-random generator (src/common/pg_prng.c, Layer 0):
//! xoroshiro128** seeded through splitmix64. random(), random(min, max),
//! random_normal() and setseed() follow it bit for bit, so a session that
//! calls setseed(x) sees the same sequence as native PostgreSQL 18.
//! Allocator-free; the state lives in the session (session.sig).
const std = @import("std");

pub const State = struct {
    s0: u64 = 0,
    s1: u64 = 0,
    /// false until setseed or the first draw seeds the state.
    seeded: bool = false,
    /// uuidv7's previous timestamp (nanoseconds since the Unix epoch):
    /// get_real_time_ns_ascending keeps a session's values increasing.
    previous_ns: i64 = 0,

    fn rotl(x: u64, bits: u6) u64 {
        return std.math.rotl(u64, x, bits);
    }

    /// xoroshiro128**.
    pub fn next(self: *State) u64 {
        const s0 = self.s0;
        const sx = self.s1 ^ s0;
        const val = rotl(s0 *% 5, 7) *% 9;
        self.s0 = rotl(s0, 24) ^ sx ^ (sx << 16);
        self.s1 = rotl(sx, 37);
        return val;
    }

    /// pg_prng_seed: two splitmix64 draws; an all-zero state gets Knuth's
    /// LCG constants (pg_prng_seed_check).
    pub fn seed(self: *State, value: u64) void {
        var state = value;
        self.s0 = splitmix64(&state);
        self.s1 = splitmix64(&state);
        if (self.s0 == 0 and self.s1 == 0) {
            self.s0 = 0x5851F42D4C957F2D;
            self.s1 = 0x14057B7EF767814F;
        }
        self.seeded = true;
    }

    /// pg_prng_fseed: setseed's double in [-1, 1] scaled to 52 bits.
    pub fn seedFloat(self: *State, fseed: f64) void {
        const scaled: f64 = @as(f64, @floatFromInt((@as(u64, 1) << 52) - 1)) * fseed;
        const signed: i64 = @intFromFloat(scaled);
        self.seed(@bitCast(signed));
    }

    /// pg_prng_double: [0, 1) with 52 random mantissa bits.
    pub fn double(self: *State) f64 {
        const v = self.next();
        return @as(f64, @floatFromInt(v >> 12)) * 0x1.0p-52;
    }

    /// pg_prng_double_normal: one Box-Muller standard normal value.
    pub fn doubleNormal(self: *State) f64 {
        const uniform1 = 1.0 - self.double();
        const uniform2 = 1.0 - self.double();
        return @sqrt(-2.0 * @log(uniform1)) * @sin(2.0 * std.math.pi * uniform2);
    }

    /// pg_prng_uint64_range: bitmask rejection over [rmin, rmax].
    pub fn uintRange(self: *State, rmin: u64, rmax: u64) u64 {
        if (rmax <= rmin) return rmin;
        const range = rmax - rmin;
        // rshift = 63 - pg_leftmost_one_pos64(range) = leading zeros.
        const shift: u6 = @intCast(@clz(range));
        while (true) {
            const val = self.next() >> shift;
            if (val <= range) return rmin + val;
        }
    }

    /// pg_prng_int64_range.
    pub fn intRange(self: *State, rmin: i64, rmax: i64) i64 {
        if (rmax <= rmin) return rmin;
        const low: u64 = @bitCast(rmin);
        const span = @as(u64, @bitCast(rmax)) -% low;
        const value = low +% self.uintRange(0, span);
        return @bitCast(value);
    }
};

fn splitmix64(state: *u64) u64 {
    state.* +%= 0x9E3779B97f4A7C15;
    var val = state.*;
    val = (val ^ (val >> 30)) *% 0xBF58476D1CE4E5B9;
    val = (val ^ (val >> 27)) *% 0x94D049BB133111EB;
    return val ^ (val >> 31);
}
