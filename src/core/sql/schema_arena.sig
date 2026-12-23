//! Schema memory (Config.external_schema): a word arena over caller-owned
//! memory that holds the definitions of live tables. A table slot takes one
//! block sized by its definition (its columns and their per-column state)
//! when a definition is installed (CREATE, the ALTER copy, replay) and gives
//! it back when the slot is reclaimed (DROP, the old copy of an ALTER, an
//! aborted CREATE or ALTER). Nothing here allocates: the words are bound once
//! at startup from the memory plan (Database.bindSchemaMemory).
//!
//! Free blocks form an address-ordered list kept inside the free words
//! themselves (two words: size, next) and neighbours merge when a block is
//! returned, so repeated CREATE / DROP / ALTER cycles of any sizes return the
//! arena to the same free shape: no block is lost and free space never
//! splinters beyond what the live blocks separate. Acquire is first fit.
//! An exhausted arena refuses the definition (the caller reports
//! CatalogCapacity, 53200) and changes nothing.

const none: usize = ~@as(usize, 0);

pub const Arena = struct {
    words: []u64 = &.{},
    /// Offset of the first free block (`none`: the arena is full).
    free: usize = none,
    /// Words held by live blocks, and the most ever held at once.
    used: usize = 0,
    peak: usize = 0,
    /// Live blocks.
    blocks: usize = 0,

    /// Smallest block: a free block keeps its size and link in two words.
    pub const min_words: usize = 2;

    pub fn init(words: []u64) Arena {
        var arena: Arena = .{ .words = words };
        if (words.len >= min_words) {
            words[0] = words.len;
            words[1] = none;
            arena.free = 0;
        }
        return arena;
    }

    pub fn capacity(self: *const Arena) usize {
        return self.words.len;
    }

    /// Words a request of `count` takes (at least min_words).
    pub fn rounded(count: usize) usize {
        return @max(count, min_words);
    }

    /// A block of exactly `count` words (rounded up to min_words), or null
    /// when no free block is large enough. The words are uninitialized.
    pub fn acquire(self: *Arena, count: usize) ?[]u64 {
        if (count == 0) return self.words[0..0];
        const want = rounded(count);
        var previous: usize = none;
        var at = self.free;
        while (at != none) {
            const size: usize = @intCast(self.words[at]);
            const next: usize = @intCast(self.words[at + 1]);
            if (size >= want) {
                const rest = size - want;
                if (rest >= min_words) {
                    // Keep the head of the free block free; hand out its tail.
                    self.words[at] = rest;
                    const start = at + rest;
                    self.take(want);
                    return self.words[start..][0..want];
                }
                // Hand out the whole block (a remainder under min_words
                // stays with it and returns with it).
                self.link(previous, next);
                self.take(size);
                return self.words[at..][0..size];
            }
            previous = at;
            at = next;
        }
        return null;
    }

    fn take(self: *Arena, words: usize) void {
        self.used += words;
        self.blocks += 1;
        if (self.used > self.peak) self.peak = self.used;
    }

    fn link(self: *Arena, previous: usize, next: usize) void {
        if (previous == none) self.free = next else self.words[previous + 1] = next;
    }

    /// Returns a block acquire handed out (the whole slice it returned).
    pub fn release(self: *Arena, block: []u64) void {
        if (block.len == 0) return;
        const start: usize = block.ptr - self.words.ptr;
        const size: usize = block.len;
        self.used -= block.len;
        self.blocks -= 1;
        // Address-ordered insertion, merging with both neighbours.
        var previous: usize = none;
        var at = self.free;
        while (at != none and at < start) {
            previous = at;
            at = @intCast(self.words[at + 1]);
        }
        var head = start;
        self.words[head] = size;
        self.words[head + 1] = at;
        if (at != none and head + size == at) {
            self.words[head] += self.words[at];
            self.words[head + 1] = self.words[at + 1];
        }
        if (previous != none and previous + @as(usize, @intCast(self.words[previous])) == head) {
            self.words[previous] += self.words[head];
            self.words[previous + 1] = self.words[head + 1];
            head = previous;
        } else self.link(previous, head);
    }

    /// Whether `block` lies inside the arena.
    pub fn owns(self: *const Arena, block: []const u64) bool {
        const start = @intFromPtr(self.words.ptr);
        const at = @intFromPtr(block.ptr);
        return block.len != 0 and at >= start and at + block.len * 8 <= start + self.words.len * 8;
    }

    /// Free words and the largest free block (diagnostics and contracts).
    pub const Shape = struct { free: usize, largest: usize, pieces: usize };

    pub fn shape(self: *const Arena) Shape {
        var out: Shape = .{ .free = 0, .largest = 0, .pieces = 0 };
        var at = self.free;
        while (at != none) {
            const size: usize = @intCast(self.words[at]);
            out.free += size;
            out.largest = @max(out.largest, size);
            out.pieces += 1;
            at = @intCast(self.words[at + 1]);
        }
        return out;
    }
};
