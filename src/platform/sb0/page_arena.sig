//! Fixed page arena for native SB0 page_region reservations while the
//! kernel has no memory objects (galaxy's SB0 dispatcher answers
//! memobj_create/map with not_supported, and the BHB heap belongs to the
//! kernel's personality allocator, which places thread stacks there).
//!
//! The backing bytes are one static array in the executable's .bss, sized at
//! build time. Reservations are page runs tracked in a sorted fixed table
//! (first fit, exact release, no splitting of a live run); fresh runs are
//! zeroed like anonymous OS pages. Thread-safe behind one spin gate. This is
//! the OS-page provider, not a heap: callers still own typed layouts.
const std = @import("std");

pub const page_bytes: usize = 4096;

pub fn PageArena(comptime max_regions: usize) type {
    return struct {
        const Self = @This();
        base: [*]u8 = undefined,
        pages: usize = 0,
        starts: [max_regions]usize = undefined,
        counts: [max_regions]usize = undefined,
        len: usize = 0,
        used_pages: usize = 0,
        gate: std.atomic.Value(u32) = .init(0),

        /// `backing` must be page aligned; trailing partial pages are unused.
        pub fn init(backing: []align(page_bytes) u8) Self {
            return .{ .base = backing.ptr, .pages = backing.len / page_bytes };
        }

        fn lock(self: *Self) void {
            while (self.gate.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
        }
        fn unlock(self: *Self) void {
            self.gate.store(0, .release);
        }

        /// A zeroed, page-aligned run covering `bytes`, or null.
        pub fn reserve(self: *Self, bytes: usize) ?[]u8 {
            if (bytes == 0) return null;
            const need = std.math.divCeil(usize, bytes, page_bytes) catch return null;
            self.lock();
            const start = found: {
                defer self.unlock();
                if (self.len == max_regions or need > self.pages) return null;
                var previous_end: usize = 0;
                var at: usize = 0;
                while (at <= self.len) : (at += 1) {
                    const next = if (at == self.len) self.pages else self.starts[at];
                    if (next - previous_end >= need) {
                        std.mem.copyBackwards(usize, self.starts[at + 1 .. self.len + 1], self.starts[at..self.len]);
                        std.mem.copyBackwards(usize, self.counts[at + 1 .. self.len + 1], self.counts[at..self.len]);
                        self.starts[at] = previous_end;
                        self.counts[at] = need;
                        self.len += 1;
                        self.used_pages += need;
                        break :found previous_end;
                    }
                    if (at < self.len) previous_end = self.starts[at] + self.counts[at];
                }
                return null;
            };
            const region = self.base[start * page_bytes ..][0 .. need * page_bytes];
            @memset(region, 0);
            return region[0..bytes];
        }

        pub fn owns(self: *const Self, ptr: [*]const u8) bool {
            const address = @intFromPtr(ptr);
            const base = @intFromPtr(self.base);
            return self.pages != 0 and address >= base and address < base + self.pages * page_bytes;
        }

        /// Release exactly a run returned by reserve. false: not a live run.
        pub fn release(self: *Self, ptr: [*]const u8) bool {
            if (!self.owns(ptr)) return false;
            const offset = @intFromPtr(ptr) - @intFromPtr(self.base);
            if (offset % page_bytes != 0) return false;
            const start = offset / page_bytes;
            self.lock();
            defer self.unlock();
            for (self.starts[0..self.len], 0..) |value, at| {
                if (value != start) continue;
                self.used_pages -= self.counts[at];
                std.mem.copyForwards(usize, self.starts[at .. self.len - 1], self.starts[at + 1 .. self.len]);
                std.mem.copyForwards(usize, self.counts[at .. self.len - 1], self.counts[at + 1 .. self.len]);
                self.len -= 1;
                return true;
            }
            return false;
        }
    };
}
