//! Puts a signed boot partition image on a whole drive, with a data
//! partition in the rest of it, or puts only the boot partition back on a
//! drive it set up before. A state machine: each `step` does one bounded
//! piece of work, so the caller's core stays responsive and can say how far
//! it is.
//!
//! What it never does: write a byte before the image's signature is good,
//! write outside the boot partition in a repair, or leave a drive that
//! stopped half way looking finished. For that last one the order matters:
//!
//!   verify     the whole image against its signature (nothing written)
//!   plan       the drive fits; a repair: its tables are exactly the layout
//!              written here, else it stops with nothing changed
//!   keep       a repair: the owner's small files (Config.keep) read from
//!              the old boot partition into memory, and a copy of them put
//!              in the partition's last blocks, which no file has. Flushed.
//!              An install: the files the caller hands over (Config.bring),
//!              into memory only
//!   forget     an install: both old partition tables cleared; a repair: the
//!              boot partition's first block cleared. Flushed.
//!   data       an install: the data partition's first mebibyte cleared, so
//!              that its owner formats it
//!   copy       the image, all but its first block, the kept files in
//!              their places in it; flushed
//!   read back  the whole boot partition against the verified digest (the
//!              kept files' blocks against what was kept)
//!   seal       the first block (what makes it a file system); flushed and
//!              read back
//!   tidy       a repair: the copy of the kept files cleared
//!   tables     an install: the backup table, flushed; the primary one, its
//!              header last, flushed; both read back
//!
//! So until the last block is on the medium firmware finds no partition to
//! start, and a repair that stopped can be repaired again. Wherever it
//! stopped, the owner's files are in the old volume, in the copy or in the
//! new volume, and the next repair looks there. An old volume that cannot
//! be read stops nothing: the repair goes on without them (`left`).
//!
//! The layout (fixed: a repair recognises it) is in 512-byte blocks:
//!   2048 to 657407     EFI System Partition, 320 MiB, its unique GUID
//!                      starting with "GLXI"
//!   657408 to the end  the data partition
//! A drive with 4096-byte blocks is refused: the image is a FAT volume of
//! 512-byte sectors, which firmware reads only on a drive with such blocks.

const std = @import("std");
const block = @import("block.sig");
const gpt = @import("gpt.sig");
const fat = @import("fat_lookup.sig");
const Sha256 = std.crypto.hash.sha2.Sha256;
const Ed25519 = std.crypto.sign.Ed25519;

pub const BLOCK = 512;
pub const ESP_FIRST: u64 = 2048;
/// The first bytes of a boot partition's unique GUID (the loader looks for
/// them too).
pub const MARK = "GLXI".*;
/// How much of the data partition is cleared.
pub const DATA_CLEAR: u64 = 1 << 20;

/// The sizes: the shipped ones, unless a test wants a small image.
pub const Shape = struct {
    /// The boot partition and its image, whole mebibytes.
    image_bytes: u64 = 320 << 20,
    /// The smallest drive worth it (the data partition gets the rest).
    min_drive_bytes: u64 = 8 << 30,

    pub fn espLast(s: Shape) u64 {
        return ESP_FIRST + s.image_bytes / BLOCK - 1;
    }
    pub fn dataFirst(s: Shape) u64 {
        return s.espLast() + 1;
    }
};

/// The image's bytes, wherever they are.
pub const Source = struct {
    ctx: *anyopaque,
    bytes: u64,
    /// False when they could not be read (the stick was pulled out).
    readAt: *const fn (*anyopaque, offset: u64, out: []u8) bool,
};

/// A small file of the owner's that a repair carries over, or an install
/// brings along: the image has it too, blank, `bytes` long (whole blocks).
pub const Keep = struct {
    /// As FAT stores it, in the folder Config.keep_in.
    name: [11]u8,
    bytes: u16,
    /// It is always there and always this long. Otherwise it may be missing,
    /// or shorter (written on another computer): then spaces follow it.
    exact: bool = false,
    /// Its bytes make sense (a damaged volume's may not).
    good: *const fn ([]const u8) bool = &isText,
};
pub const MAX_KEEP = 16;
/// Room for all of them, in blocks.
pub const KEEP_BLOCKS = 32;
/// The end of the boot partition, where their copy waits out a repair.
pub const COPY_BYTES: u64 = 64 * BLOCK;
const COPY_MAGIC = "GLXKEEP1";
const COPY_SUM = BLOCK - 32;

/// Nothing written in it: an image's blank file.
fn isBlank(b: []const u8) bool {
    for (b) |c| if (c != 0 and !std.ascii.isWhitespace(c)) return false;
    return true;
}
/// Printable, whatever the language (a file may be UTF-8).
pub fn isText(b: []const u8) bool {
    for (b) |c| if (c < ' ' and !std.ascii.isWhitespace(c) or c == 0x7f) return false;
    return true;
}

/// Where the owner's files come from when the drive has none: the system
/// the job is run from. An install has no old boot partition to read; a
/// repair takes a file from here only where the old one is blank.
pub const Bring = struct {
    ctx: *anyopaque,
    /// The file `name` into `out`, all of it. False: it is not to be had.
    readFile: *const fn (*anyopaque, name: *const [11]u8, out: []u8) bool,
};

/// What is asked for.
pub const Kind = enum { install, repair };

pub const Config = struct {
    kind: Kind,
    source: Source,
    /// The Ed25519 signature of the image's SHA-256 digest (its 32 bytes),
    /// and the key it must be from.
    signature: [64]u8,
    public_key: [32]u8,
    /// The data partition's type.
    data_type: [16]u8,
    /// The volume label the image must carry, as FAT pads it.
    label: [11]u8,
    /// 48 random bytes for the disk's and the partitions' GUIDs.
    random: [48]u8,
    shape: Shape = .{},
    /// What a repair carries over, and an install when `bring` has it; and
    /// the folder it is in.
    keep: []const Keep = &.{},
    bring: ?Bring = null,
    keep_in: [11]u8 = "GALAXY     ".*,
};

pub const Why = enum {
    none,
    /// The image is not one: its size or its file system.
    image,
    /// Its bytes and the signature do not belong together.
    signature,
    /// The image stopped being readable.
    source,
    block_size,
    too_small,
    removable,
    /// Another drive answers where the chosen one was.
    another,
    /// Other drives hold the rest of what is on it.
    member,
    /// A repair: the drive's tables are not the ones written here.
    layout,
    drive_read,
    drive_write,
    /// What was read back is not what was written.
    mismatch,

    /// In words for a person.
    pub fn text(w: Why) []const u8 {
        return switch (w) {
            .none => "",
            .image => "the installer image is damaged",
            .signature => "the installer image's signature is not valid",
            .source => "the installer image could not be read",
            .block_size => "the drive uses 4096-byte blocks",
            .too_small => "the drive is too small",
            .removable => "the drive is removable",
            .another => "the drive that answers is not the one you confirmed",
            .member => "the drive is part of a RAID or LVM volume",
            .layout => "the drive's partitions are not the ones Galaxy makes",
            .drive_read => "the drive could not be read",
            .drive_write => "the drive could not be written",
            .mismatch => "the drive did not keep what was written",
        };
    }
};

pub const Phase = enum { verify, plan, keep, forget, data, copy, read_back, seal, tidy, tables, check, done, failed, cancelled };

/// Room for one piece: whole 4 KiB, at least one. The bigger, the faster.
pub const MIN_BUFFER = 4096;

pub const Job = struct {
    phase: Phase = .verify,
    why: Why = .none,
    /// Something on the drive was changed (or may have been).
    touched: bool = false,
    disk: block.Disk,
    config: Config,
    buffer: []u8,
    at: u64 = 0,
    hash: Sha256 = Sha256.init(.{}),
    digest: [32]u8 = undefined,
    /// The image's first block, kept back until the rest is proven.
    first_block: [BLOCK]u8 = undefined,
    table: gpt.Table = .{},
    other: gpt.Table = .{},

    /// Where the kept files were found.
    old: enum { nowhere, volume, copy, brought } = .nowhere,
    /// Each one of config.keep: blank or not there, kept, or left behind
    /// (it had something in it, or that cannot be told).
    fate: [MAX_KEEP]enum { blank, kept, left } = @splat(.blank),
    /// Their bytes, the image's own in the same blocks, and where in the
    /// boot partition those blocks are (0: not used).
    kept: [KEEP_BLOCKS][BLOCK]u8 = undefined,
    blanks: [KEEP_BLOCKS][BLOCK]u8 = undefined,
    places: [KEEP_BLOCKS]u32 = @splat(0),
    /// The image's end is empty, so a copy can be there; it is there.
    tail_empty: bool = true,
    copied: bool = false,
    /// Files a repair took from the caller, the drive having them blank.
    brought: usize = 0,

    /// `buffer` is the job's until it ends.
    pub fn start(j: *Job, disk: block.Disk, config: Config, buffer: []u8) void {
        std.debug.assert(buffer.len >= MIN_BUFFER and buffer.len % 4096 == 0);
        var need: usize = 0;
        for (config.keep) |k| {
            std.debug.assert(k.bytes > 0 and k.bytes % BLOCK == 0);
            need += k.bytes / BLOCK;
        }
        std.debug.assert(config.keep.len <= MAX_KEEP and need <= KEEP_BLOCKS);
        const most: usize = @max(disk.max_bytes & ~@as(u32, 4095), MIN_BUFFER);
        j.* = .{ .disk = disk, .config = config, .buffer = buffer[0..@min(buffer.len, most)] };
    }

    fn image(j: *const Job) u64 {
        return j.config.shape.image_bytes;
    }

    pub fn over(j: *const Job) bool {
        return j.phase == .done or j.phase == .failed or j.phase == .cancelled;
    }

    /// Give up: only while nothing was written. False once it is too late.
    pub fn cancel(j: *Job) bool {
        if (j.over() or j.touched) return false;
        j.phase = .cancelled;
        j.wipe();
        return true;
    }

    /// 0 to 100, never going back.
    pub fn percent(j: *const Job) u8 {
        const part: u64 = if (j.at >= j.image()) 100 else j.at * 100 / j.image();
        return @intCast(switch (j.phase) {
            .verify => part * 20 / 100,
            .plan, .keep, .forget, .data => 20,
            .copy => 20 + part * 50 / 100,
            .read_back => 70 + part * 28 / 100,
            .seal, .tidy, .tables, .check => 98,
            .done => 100,
            .failed, .cancelled => 0,
        });
    }

    /// One piece of the work. Call until `over`.
    pub fn step(j: *Job) void {
        switch (j.phase) {
            .verify => j.verify(),
            .plan => j.plan(),
            .keep => j.keep(),
            .forget => j.forget(),
            .data => j.clearData(),
            .copy => j.copy(),
            .read_back => j.readBack(),
            .seal => j.seal(),
            .tidy => j.tidy(),
            .tables => j.writeTables(),
            .check => j.check(),
            .done, .failed, .cancelled => {},
        }
        if (j.over()) j.wipe();
    }

    /// The owner's files do not stay in memory.
    fn wipe(j: *Job) void {
        std.crypto.secureZero(u8, std.mem.asBytes(&j.kept));
        std.crypto.secureZero(u8, std.mem.asBytes(&j.blanks));
        std.crypto.secureZero(u8, j.buffer);
    }

    /// How many of the files to keep were left behind.
    pub fn left(j: *const Job) usize {
        return std.mem.count(@TypeOf(j.fate[0]), &j.fate, &.{.left});
    }
    pub fn keptCount(j: *const Job) usize {
        return std.mem.count(@TypeOf(j.fate[0]), &j.fate, &.{.kept});
    }

    /// The caller found a reason to go no further. (The drive is as `touched`
    /// says; nothing more is written.)
    pub fn stop(j: *Job, why: Why) void {
        if (j.over()) return;
        j.fail(why);
        j.wipe();
    }

    fn fail(j: *Job, why: Why) void {
        j.why = why;
        j.phase = .failed;
    }

    fn next(j: *Job, p: Phase) void {
        j.at = 0;
        j.phase = p;
    }

    fn verify(j: *Job) void {
        if (j.config.source.bytes != j.image()) return j.fail(.image);
        const n: usize = @intCast(@min(j.image() - j.at, j.buffer.len));
        const piece = j.buffer[0..n];
        if (!j.config.source.readAt(j.config.source.ctx, j.at, piece)) return j.fail(.source);
        if (j.at == 0) {
            j.hash = Sha256.init(.{});
            j.first_block = piece[0..BLOCK].*;
        }
        j.hash.update(piece);
        const tail = j.image() - COPY_BYTES;
        if (j.at + n > tail and !std.mem.allEqual(u8, piece[@intCast(@max(tail, j.at) - j.at)..], 0)) j.tail_empty = false;
        j.at += n;
        if (j.at < j.image()) return;
        j.hash.final(&j.digest);
        if (!signed(j.digest, j.config.signature, j.config.public_key)) return j.fail(.signature);
        // (signed bytes from here on; still, only what firmware can start)
        if (!bootVolume(&j.first_block, &j.config.label, j.config.shape)) return j.fail(.image);
        j.next(.plan);
    }

    fn plan(j: *Job) void {
        const d = j.disk;
        if (d.removable) return j.fail(.removable);
        if (refusal(d, j.config.shape)) |w| {
            // (a repair only needs the drive to be laid out right)
            if (j.config.kind == .install or w != .too_small) return j.fail(w);
        }
        // (one piece must fit in one transfer)
        if (d.max_bytes < MIN_BUFFER) return j.fail(.block_size);
        if (j.config.kind == .repair) {
            checkLayout(d, j.config.shape, &j.config.data_type, &j.table, &j.other) catch |err| return j.fail(switch (err) {
                error.Layout => .layout,
                else => .drive_read,
            });
        } else {
            const m = memberOf(d) catch return j.fail(.drive_read);
            if (m != null) return j.fail(.member);
            layout(&j.table, d.blocks, &j.config);
        }
        const has_files = j.config.kind == .repair or j.config.bring != null;
        j.next(if (has_files and j.config.keep.len > 0) .keep else .forget);
    }

    /// The owner's files into memory, and a repair's copy of them onto the
    /// drive. Nothing here but a failed write ends the job.
    fn keep(j: *Job) void {
        if (j.config.kind == .install) {
            j.bringFiles();
            _ = j.findPlaces();
            return j.next(.forget);
        }
        const last = j.config.shape.espLast();
        const old: ?fat.Volume = fat.Volume.open(j.disk, ESP_FIRST, last) catch null;
        const there = if (old) |*v| (v.find(&.{j.config.keep_in}, true) catch null) != null else false;
        if (there) {
            j.old = .volume;
            var slot: usize = 0;
            for (j.config.keep, 0..) |*k, i| {
                j.fate[i] = j.take(&old.?, k, slot);
                slot += k.bytes / BLOCK;
            }
        } else if (j.loadCopy()) {
            j.old = .copy;
        } else for (j.config.keep, 0..) |k, i| {
            if (k.exact) j.fate[i] = .left;
        }

        if (j.old == .volume or j.old == .copy) j.fillBlanks();

        const new = j.findPlaces();
        if (j.keptCount() > 0 and j.tail_empty) {
            if (fat.tailFree(&new.?, j.image() / BLOCK - 1, COPY_BYTES / BLOCK) catch false) {
                // (a copy that is there already is not written again)
                if (j.old != .copy) {
                    j.touched = true;
                    // The old volume may still start: if one of its files
                    // has these blocks, it is ended first.
                    if (!(fat.tailFree(&old.?, last, COPY_BYTES / BLOCK) catch false)) {
                        const zero: [BLOCK]u8 = @splat(0);
                        j.disk.write(ESP_FIRST, &zero) catch |e| return j.writeFailed(e);
                        j.disk.flush() catch return j.fail(.drive_write);
                    }
                    j.writeCopy() catch |e| return j.writeFailed(e);
                }
                j.copied = true;
            }
        }
        j.next(.forget);
    }

    /// An install: what the caller has of the owner's files, into `kept`.
    fn bringFiles(j: *Job) void {
        const from = j.config.bring orelse return;
        j.old = .brought;
        var slot: usize = 0;
        for (j.config.keep, 0..) |*k, i| {
            const n = k.bytes / BLOCK;
            const to = std.mem.sliceAsBytes(j.kept[slot..][0..n]);
            slot += n;
            j.fate[i] = if (!from.readFile(from.ctx, &k.name, to)) .left else if (isBlank(to)) .blank else if (k.good(to)) .kept else .left;
        }
    }

    /// A repair: files the drive has blank, from the caller if it has them.
    fn fillBlanks(j: *Job) void {
        const from = j.config.bring orelse return;
        var slot: usize = 0;
        for (j.config.keep, 0..) |*k, i| {
            const n = k.bytes / BLOCK;
            const to = std.mem.sliceAsBytes(j.kept[slot..][0..n]);
            slot += n;
            if (j.fate[i] != .blank) continue;
            if (from.readFile(from.ctx, &k.name, to) and !isBlank(to) and k.good(to)) {
                j.fate[i] = .kept;
                j.brought += 1;
            } else @memset(to, ' ');
        }
    }

    /// The kept files' places in the image (its own blank files). A file
    /// without one is left behind.
    fn findPlaces(j: *Job) ?fat.Volume {
        const image_disk = block.Disk{
            .ctx = @ptrCast(&j.config.source),
            .vtable = &.{ .read = imageRead, .write = imageWrite, .flush = imageFlush },
            .blocks = j.image() / BLOCK,
            .block_bytes = BLOCK,
            .max_bytes = MIN_BUFFER,
        };
        const new: ?fat.Volume = fat.Volume.open(image_disk, 0, image_disk.blocks - 1) catch null;
        var slot: usize = 0;
        for (j.config.keep, 0..) |*k, i| {
            const n = k.bytes / BLOCK;
            if (j.fate[i] == .kept and !j.place(if (new) |*v| v else null, k, slot)) {
                j.fate[i] = .left;
                @memset(j.places[slot..][0..n], 0);
            }
            slot += n;
        }
        return new;
    }

    /// One file of the old volume into `kept`, from `slot`.
    fn take(j: *Job, v: *const fat.Volume, k: *const Keep, slot: usize) @TypeOf(j.fate[0]) {
        const f = (v.find(&.{ j.config.keep_in, k.name }, false) catch return .left) orelse
            return if (k.exact) .left else .blank;
        if (f.size == 0 and !k.exact) return .blank;
        if (f.size > k.bytes or (k.exact and f.size != k.bytes)) return .left;
        var at: [KEEP_BLOCKS]u32 = undefined;
        const n = (fat.blocksOf(v, f, &at) catch return .left) orelse return .left;
        const to = std.mem.sliceAsBytes(j.kept[slot..][0 .. k.bytes / BLOCK]);
        for (at[0..n], 0..) |b, i| j.disk.read(ESP_FIRST + b, to[i * BLOCK ..][0..BLOCK]) catch return .left;
        @memset(to[f.size..], ' ');
        if (isBlank(to)) return .blank;
        return if (k.good(to)) .kept else .left;
    }

    /// Where the image has `k`, and its own bytes there.
    fn place(j: *Job, volume: ?*const fat.Volume, k: *const Keep, slot: usize) bool {
        const v = volume orelse return false;
        const n = k.bytes / BLOCK;
        const f = (v.find(&.{ j.config.keep_in, k.name }, false) catch return false) orelse return false;
        if (f.size != k.bytes) return false;
        const got = (fat.blocksOf(v, f, j.places[slot..][0..n]) catch return false) orelse return false;
        if (got != n) return false;
        for (j.places[slot..][0..n], j.blanks[slot..][0..n]) |b, *to| {
            if (!j.config.source.readAt(j.config.source.ctx, @as(u64, b) * BLOCK, to)) return false;
        }
        // (only a blank file is a place for it)
        return isBlank(std.mem.sliceAsBytes(j.blanks[slot..][0..n]));
    }

    fn copyAt(j: *const Job) u64 {
        return j.config.shape.espLast() + 1 - COPY_BYTES / BLOCK;
    }

    /// The copy: a block that names the files, with the SHA-256 of itself
    /// and of the `kept` blocks that follow it.
    fn writeCopy(j: *Job) block.Error!void {
        var head: [BLOCK]u8 = @splat(0);
        head[0..8].* = COPY_MAGIC.*;
        head[8] = @intCast(j.config.keep.len);
        var slot: usize = 0;
        for (j.config.keep, 0..) |k, i| {
            const n = k.bytes / BLOCK;
            const e = head[16 + i * 16 ..][0..16];
            e[0..11].* = k.name;
            e[11] = @intFromBool(j.fate[i] == .kept);
            e[12] = @intCast(slot);
            e[13] = @intCast(n);
            // (a damaged file's bytes are not copied)
            if (j.fate[i] != .kept) @memset(std.mem.sliceAsBytes(j.kept[slot..][0..n]), 0);
            slot += n;
        }
        @memset(std.mem.sliceAsBytes(j.kept[slot..]), 0);
        head[COPY_SUM..].* = copySum(&head, &j.kept);
        try j.disk.write(j.copyAt(), &head);
        for (&j.kept, 1..) |*b, i| try j.disk.write(j.copyAt() + i, b);
        try j.disk.flush();
    }

    /// The copy an interrupted repair left, into `kept`.
    fn loadCopy(j: *Job) bool {
        var head: [BLOCK]u8 = undefined;
        j.disk.read(j.copyAt(), &head) catch return false;
        if (!std.mem.eql(u8, head[0..8], COPY_MAGIC) or head[8] > MAX_KEEP) return false;
        // (`blanks` is not filled yet: a core's stack is small)
        const all = &j.blanks;
        for (all, 1..) |*b, i| j.disk.read(j.copyAt() + i, b) catch return false;
        if (!std.mem.eql(u8, head[COPY_SUM..], &copySum(&head, all))) return false;
        // (by name: another build may keep other files)
        var slot: usize = 0;
        for (j.config.keep, 0..) |k, i| {
            const n = k.bytes / BLOCK;
            defer slot += n;
            j.fate[i] = if (k.exact) .left else .blank;
            for (0..head[8]) |x| {
                const e = head[16 + x * 16 ..][0..16];
                if (!std.mem.eql(u8, e[0..11], &k.name)) continue;
                if (e[11] == 0) break;
                j.fate[i] = .left;
                if (e[13] != n or @as(usize, e[12]) + n > KEEP_BLOCKS) break;
                @memcpy(j.kept[slot..][0..n], all[e[12]..][0..n]);
                j.fate[i] = .kept;
                break;
            }
        }
        return true;
    }

    fn forget(j: *Job) void {
        const zero = j.buffer[0..4096];
        @memset(zero, 0);
        if (j.config.kind == .repair) {
            j.touched = true;
            j.disk.write(ESP_FIRST, zero[0..BLOCK]) catch |e| return j.writeFailed(e);
            j.disk.flush() catch return j.fail(.drive_write);
            return j.next(.copy);
        }
        // (the first mebibyte and the last: tables, and what another
        // system's tools may keep there)
        const ends = [_]u64{ 0, j.disk.blocks - ESP_FIRST };
        const each = 4096 / BLOCK;
        // The backup first: were the primary gone and the backup still
        // there, firmware would put the old one back.
        const base = ends[if (j.at < ESP_FIRST) 1 else 0];
        const rel = j.at % ESP_FIRST;
        for (0..64) |i| {
            if (rel + i * each >= ESP_FIRST) break;
            const was = j.touched;
            j.touched = true;
            j.disk.write(base + rel + i * each, zero) catch |e| {
                if (!was and e == error.ReadOnly) j.touched = false;
                return j.fail(.drive_write);
            };
            j.at += each;
        }
        if (j.at < 2 * ESP_FIRST) return;
        j.disk.flush() catch return j.fail(.drive_write);
        j.next(.data);
    }

    fn writeFailed(j: *Job, e: block.Error) void {
        if (e == error.ReadOnly) j.touched = false;
        j.fail(.drive_write);
    }

    fn clearData(j: *Job) void {
        const zero = j.buffer[0..4096];
        @memset(zero, 0);
        for (0..64) |_| {
            if (j.at >= DATA_CLEAR) break;
            j.disk.write(j.config.shape.dataFirst() + j.at / BLOCK, zero) catch return j.fail(.drive_write);
            j.at += zero.len;
        }
        if (j.at >= DATA_CLEAR) j.next(.copy);
    }

    /// How much of the image is copied and read back: the copy of the kept
    /// files stays until the end is over (the image is empty there).
    fn end(j: *const Job) u64 {
        return if (j.copied) j.image() - COPY_BYTES else j.image();
    }

    fn copy(j: *Job) void {
        const n: usize = @intCast(@min(j.end() - j.at, j.buffer.len));
        const piece = j.buffer[0..n];
        if (!j.config.source.readAt(j.config.source.ctx, j.at, piece)) return j.fail(.source);
        // (the first block stays empty until everything else is proven)
        if (j.at == 0) @memset(piece[0..BLOCK], 0);
        for (j.places, &j.kept) |p, *b| {
            if (inPiece(p, j.at, n)) |o| piece[o..][0..BLOCK].* = b.*;
        }
        j.disk.write(ESP_FIRST + j.at / BLOCK, piece) catch return j.fail(.drive_write);
        j.at += n;
        if (j.at < j.end()) return;
        j.disk.flush() catch return j.fail(.drive_write);
        j.next(.read_back);
    }

    /// Where in a piece of `n` bytes from `at` the image's block `p` is.
    fn inPiece(p: u32, at: u64, n: usize) ?usize {
        const o = @as(u64, p) * BLOCK;
        return if (p != 0 and o >= at and o < at + n) @intCast(o - at) else null;
    }

    fn readBack(j: *Job) void {
        const n: usize = @intCast(@min(j.end() - j.at, j.buffer.len));
        const piece = j.buffer[0..n];
        j.disk.read(ESP_FIRST + j.at / BLOCK, piece) catch return j.fail(.drive_read);
        if (j.at == 0) {
            j.hash = Sha256.init(.{});
            if (!std.mem.allEqual(u8, piece[0..BLOCK], 0)) return j.fail(.mismatch);
            piece[0..BLOCK].* = j.first_block;
        }
        // The kept files are there; the digest is over the image's own bytes.
        for (j.places, &j.kept, &j.blanks) |p, *want, *own| {
            const b = piece[inPiece(p, j.at, n) orelse continue ..][0..BLOCK];
            if (!std.mem.eql(u8, b, want)) return j.fail(.mismatch);
            b.* = own.*;
        }
        j.hash.update(piece);
        j.at += n;
        if (j.at < j.end()) return;
        if (j.copied) j.hash.update(&@as([COPY_BYTES]u8, @splat(0)));
        var got: [32]u8 = undefined;
        j.hash.final(&got);
        if (!std.mem.eql(u8, &got, &j.digest)) return j.fail(.mismatch);
        if (j.config.kind == .install) {
            // (the data partition's start is empty on the medium too)
            const head = j.buffer[0..@min(j.buffer.len, DATA_CLEAR)];
            j.disk.read(j.config.shape.dataFirst(), head) catch return j.fail(.drive_read);
            if (!std.mem.allEqual(u8, head, 0)) return j.fail(.mismatch);
        }
        j.next(.seal);
    }

    fn seal(j: *Job) void {
        const b = j.buffer[0..BLOCK];
        b.* = j.first_block;
        j.disk.write(ESP_FIRST, b) catch return j.fail(.drive_write);
        j.disk.flush() catch return j.fail(.drive_write);
        @memset(b, 0);
        j.disk.read(ESP_FIRST, b) catch return j.fail(.drive_read);
        if (!std.mem.eql(u8, b, &j.first_block)) return j.fail(.mismatch);
        j.next(if (j.config.kind == .install) .tables else if (j.copied) .tidy else .check);
    }

    /// The new volume is whole and has the files: their copy goes.
    fn tidy(j: *Job) void {
        const b = j.buffer[0..4096];
        @memset(b, 0);
        var at: u64 = 0;
        while (at < COPY_BYTES) : (at += b.len) j.disk.write(j.copyAt() + at / BLOCK, b) catch return j.fail(.drive_write);
        j.disk.flush() catch return j.fail(.drive_write);
        at = 0;
        while (at < COPY_BYTES) : (at += b.len) {
            j.disk.read(j.copyAt() + at / BLOCK, b) catch return j.fail(.drive_read);
            if (!std.mem.allEqual(u8, b, 0)) return j.fail(.mismatch);
        }
        j.next(.check);
    }

    fn writeTables(j: *Job) void {
        gpt.writeBackup(j.disk, &j.table) catch return j.fail(.drive_write);
        gpt.writePrimary(j.disk, &j.table) catch return j.fail(.drive_write);
        j.next(.check);
    }

    fn check(j: *Job) void {
        checkLayout(j.disk, j.config.shape, &j.config.data_type, &j.table, &j.other) catch |err| return j.fail(switch (err) {
            error.Layout => .mismatch,
            else => .drive_read,
        });
        j.next(.done);
    }
};

fn copySum(head: *const [BLOCK]u8, kept: *const [KEEP_BLOCKS][BLOCK]u8) [32]u8 {
    var h = Sha256.init(.{});
    h.update(head[0..COPY_SUM]);
    h.update(std.mem.asBytes(kept));
    var sum: [32]u8 = undefined;
    h.final(&sum);
    return sum;
}

/// The image as a drive that is only read.
fn imageRead(ctx: *anyopaque, lba: u64, out: []u8) block.Error!void {
    const s: *const Source = @ptrCast(@alignCast(ctx));
    if (lba * BLOCK + out.len > s.bytes) return error.Range;
    if (!s.readAt(s.ctx, lba * BLOCK, out)) return error.Device;
}
fn imageWrite(_: *anyopaque, _: u64, _: []const u8) block.Error!void {
    return error.ReadOnly;
}
fn imageFlush(_: *anyopaque) block.Error!void {}

/// `signature` is `key`'s over the 32 bytes of `digest`.
pub fn signed(digest: [32]u8, signature: [64]u8, key: [32]u8) bool {
    const pk = Ed25519.PublicKey.fromBytes(key) catch return false;
    Ed25519.Signature.fromBytes(signature).verify(&digest, pk) catch return false;
    return true;
}

/// The image's first block: a FAT32 volume of this size, with 512-byte
/// sectors and this label.
pub fn bootVolume(b: *const [BLOCK]u8, label: *const [11]u8, shape: Shape) bool {
    return b[510] == 0x55 and b[511] == 0xaa and
        std.mem.readInt(u16, b[11..13], .little) == BLOCK and
        std.mem.readInt(u32, b[32..36], .little) == shape.image_bytes / BLOCK and
        std.mem.eql(u8, b[71..82], label) and
        std.mem.eql(u8, b[82..87], "FAT32");
}

/// Why this drive cannot take an install, or null when it can.
pub fn refusal(d: block.Disk, shape: Shape) ?Why {
    if (d.removable) return .removable;
    if (d.block_bytes != BLOCK) return .block_size;
    if (d.bytes() < shape.min_drive_bytes) return .too_small;
    return null;
}

/// What a whole drive can be one part of.
pub const Member = enum {
    intel_raid,
    linux_raid,
    lvm,

    pub fn text(m: Member) []const u8 {
        return switch (m) {
            .intel_raid => "Intel RAID volume",
            .linux_raid => "Linux RAID volume",
            .lvm => "Linux LVM volume",
        };
    }
};

/// The volume a drive (of 512-byte blocks) says it is a member of: erasing
/// it would damage what is on its other drives too. Reads a few blocks.
/// (Members that are only partitions of a drive are not looked for.)
pub fn memberOf(d: block.Disk) block.Error!?Member {
    if (d.block_bytes != BLOCK or d.blocks < 512) return error.Range;
    var b: [BLOCK]u8 align(8) = undefined;
    // Intel Matrix / Rapid Storage: the drive's last block but one.
    try d.read(d.blocks - 2, &b);
    if (std.mem.startsWith(u8, &b, "Intel Raid ISM Cfg Sig. ")) return .intel_raid;
    // Linux md, by the superblock's version: 0.90 (in the writer's byte
    // order), 1.0, 1.1, 1.2.
    for ([_]u64{ (d.blocks & ~@as(u64, 127)) - 128, (d.blocks & ~@as(u64, 7)) - 16, 0, 8 }) |at| {
        try d.read(at, &b);
        const magic = b[0..4].*;
        if (std.mem.eql(u8, &magic, &.{ 0xfc, 0x4e, 0x2b, 0xa9 }) or std.mem.eql(u8, &magic, &.{ 0xa9, 0x2b, 0x4e, 0xfc })) return .linux_raid;
    }
    // LVM2: a label in one of the first four blocks.
    for (0..4) |at| {
        try d.read(at, &b);
        if (std.mem.eql(u8, b[0..8], "LABELONE") and std.mem.eql(u8, b[24..32], "LVM2 001")) return .lvm;
    }
    return null;
}

/// The two partitions of a drive of `blocks` blocks.
fn layout(t: *gpt.Table, blocks: u64, c: *const Config) void {
    t.clear();
    const g = gpt.Geometry{ .blocks = blocks, .block_bytes = BLOCK };
    t.disk_guid = gpt.randomGuid(c.random[0..16].*);
    t.first_usable = g.firstUsable();
    t.last_usable = g.lastUsable();
    var esp = gpt.randomGuid(c.random[16..32].*);
    esp[0..4].* = MARK;
    t.set(0, .{ .type = gpt.ESP_TYPE, .unique = esp, .first = ESP_FIRST, .last = c.shape.espLast() }, "Galaxy");
    t.set(1, .{ .type = c.data_type, .unique = gpt.randomGuid(c.random[32..48].*), .first = c.shape.dataFirst(), .last = g.lastUsable() }, "Galaxy data");
}

pub const LayoutError = block.Error || error{Layout};

/// The drive has exactly the layout written here: both tables good and the
/// same, the marked boot partition, the data partition over the rest, and
/// nothing else. Leaves the table in `t` (`other` is scratch).
pub fn checkLayout(d: block.Disk, shape: Shape, data_type: *const [16]u8, t: *gpt.Table, other: *gpt.Table) LayoutError!void {
    if (d.block_bytes != BLOCK or d.blocks <= shape.dataFirst() + ESP_FIRST) return error.Layout;
    gpt.read(d, .primary, t) catch |e| return only(e);
    gpt.read(d, .backup, other) catch |e| return only(e);
    if (!gpt.same(t, other) or t.count != gpt.ENTRIES) return error.Layout;
    const g = gpt.Geometry{ .blocks = d.blocks, .block_bytes = BLOCK };
    if (t.last_usable != g.lastUsable() or t.first_usable != g.firstUsable()) return error.Layout;
    const esp = t.get(0) orelse return error.Layout;
    const data = t.get(1) orelse return error.Layout;
    if (t.used() != 2) return error.Layout;
    if (!std.mem.eql(u8, &esp.type, &gpt.ESP_TYPE) or !std.mem.eql(u8, esp.unique[0..4], &MARK)) return error.Layout;
    if (esp.first != ESP_FIRST or esp.last != shape.espLast()) return error.Layout;
    if (!std.mem.eql(u8, &data.type, data_type)) return error.Layout;
    if (data.first != shape.dataFirst() or data.last != g.lastUsable()) return error.Layout;
}

/// A table that is not good is not ours; a drive that does not answer is
/// another matter.
fn only(e: gpt.Error) LayoutError {
    return switch (e) {
        error.Range, error.Timeout, error.Device, error.ReadOnly => |b| b,
        else => error.Layout,
    };
}

test {
    _ = @import("gpt_test.sig");
    _ = @import("install_test.sig");
    _ = @import("contents.sig");
}
