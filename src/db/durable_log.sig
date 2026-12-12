//! Portable append-only committed transaction framing (Layer 0).
//! Never serializes native structs. Integers are little endian, version is 1,
//! and CRC-32 protects header and payload independently. Recovery discards a
//! torn final record, as PostgreSQL ends WAL replay at its first invalid
//! record: a physically incomplete one, or a full-length one whose header or
//! payload checksum fails (a garbled or zero-filled tail) when no complete,
//! checksum-valid later frame follows it. A corrupt record followed by a valid
//! later frame fails closed (mid-log corruption), and recovery never repairs it.
//! Backends provide length/readAt/appendAll/truncate/sync. append's success means
//! the commit trailer AND its preceding bytes have reached backend stable storage.
//! Any append error poisons a writer: do not acknowledge or continue until recovery.

pub const header_size: usize = 32;
pub const trailer_size: usize = 16;
pub const overhead: usize = header_size + trailer_size;
const magic = "RAMSQLW1";
const commit_magic = "CMIT";
/// `corrupt_tail`: the discarded tail held a complete-length record (or bytes)
/// whose checksum failed, not just a short write. Owners should report it.
pub const Recovery = struct { sequence: u64 = 0, valid_bytes: u64 = 0, truncated_tail: bool = false, corrupt_tail: bool = false };
/// A complete checksum-damaged frame may have been acknowledged before later
/// corruption. Persistent owners that promise not to discard such commits use
/// fail_closed. Both policies can repair a physically incomplete final append,
/// including one a filesystem exposes as zero bytes after a power cut (the
/// new file length reached the journal before the appended data did). Such a
/// tear starts where the previous synced append ended (the final frame's
/// first byte) or at a 512-byte sector boundary. A final frame is unwritten
/// when the file is zero from such a tear point to the end AND those zeros
/// cover a byte whose value is known and nonzero (header magic, version or
/// sequence; trailer commit magic or sequence): bytes that must be nonzero
/// but read as zero were never written, so the frame was never synced and
/// never acknowledged. Any other damage still fails closed.
pub const CorruptionPolicy = enum { fail_closed, discard_corrupt_tail };
pub const Frame = struct {
    offset: u64,
    sequence: u64,
    kind: u16,
    payload_len: u32,

    fn byteCount(self: Frame) u64 {
        return @as(u64, self.payload_len) + overhead;
    }
};

fn put(comptime T: type, out: []u8, value: T) void {
    for (0..@sizeOf(T)) |i| out[i] = @truncate(value >> @intCast(i * 8));
}
fn get(comptime T: type, input: []const u8) T {
    var value: T = 0;
    for (0..@sizeOf(T)) |i| value |= @as(T, input[i]) << @intCast(i * 8);
    return value;
}
fn equal(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (x != y) return false;
    return true;
}
/// CRC-32 (IEEE, reflected 0xEDB88320), slicing-by-8. Values are identical
/// to the original byte-at-a-time table, so every existing log stays valid.
const crc_tables = block: {
    @setEvalBranchQuota(200000);
    var tables: [8][256]u32 = undefined;
    for (0..256) |i| {
        var value: u32 = @intCast(i);
        for (0..8) |_| value = (value >> 1) ^ (if (value & 1 != 0) @as(u32, 0xedb88320) else 0);
        tables[0][i] = value;
    }
    for (0..256) |i| {
        for (1..8) |t| tables[t][i] = (tables[t - 1][i] >> 8) ^ tables[0][@as(u8, @truncate(tables[t - 1][i]))];
    }
    break :block tables;
};
pub fn checksum(bytes: []const u8) u32 {
    var crc: u32 = 0xffffffff;
    var rest = bytes;
    while (rest.len >= 8) : (rest = rest[8..]) {
        const low = crc ^ get(u32, rest[0..4]);
        const high = get(u32, rest[4..8]);
        crc = crc_tables[7][@as(u8, @truncate(low))] ^ crc_tables[6][@as(u8, @truncate(low >> 8))] ^
            crc_tables[5][@as(u8, @truncate(low >> 16))] ^ crc_tables[4][@as(u8, @truncate(low >> 24))] ^
            crc_tables[3][@as(u8, @truncate(high))] ^ crc_tables[2][@as(u8, @truncate(high >> 8))] ^
            crc_tables[1][@as(u8, @truncate(high >> 16))] ^ crc_tables[0][@as(u8, @truncate(high >> 24))];
    }
    for (rest) |byte| crc = crc_tables[0][@as(u8, @truncate(crc)) ^ byte] ^ (crc >> 8);
    return ~crc;
}

pub fn append(file: anytype, sequence: u64, payload: []const u8) !void {
    return appendKind(file, sequence, payload, 1);
}

fn encodeHeader(header: *[header_size]u8, sequence: u64, payload_len: u32, kind: u16) void {
    @memset(header, 0);
    @memcpy(header[0..8], magic);
    put(u16, header[8..10], 1);
    put(u16, header[10..12], kind);
    put(u32, header[12..16], payload_len);
    put(u64, header[16..24], sequence);
    put(u32, header[24..28], checksum(header));
}

fn encodeTrailer(trailer: *[trailer_size]u8, sequence: u64, payload: []const u8) void {
    put(u32, trailer[0..4], checksum(payload));
    @memcpy(trailer[4..8], commit_magic);
    put(u64, trailer[8..16], sequence);
}

/// Product-owned payload semantics are versioned independently from framing.
/// A nonzero kind must be checked during recovery before replaying any SQL.
pub fn appendKind(file: anytype, sequence: u64, payload: []const u8, kind: u16) !void {
    try appendKindUnsynced(file, sequence, payload, kind);
    try file.sync();
}

/// Group commit: writes one complete frame without the stable flush. The
/// record is NOT durable until the owner's later `sync` returns; the owner
/// must not acknowledge or publish it before then, and must poison the
/// writer (as appendKind does) when that sync fails. Validation is the same
/// as appendKind's, and an I/O error leaves the same unknown prefix.
pub fn appendKindUnsynced(file: anytype, sequence: u64, payload: []const u8, kind: u16) !void {
    if (kind == 0) return error.UnsupportedLogVersion;
    if (sequence == 0) return error.InvalidSequence;
    if (payload.len == 0 or payload.len > 0xffffffff) return error.InvalidPayloadLength;
    try appendFrame(file, sequence, payload, kind);
}

fn appendFrame(file: anytype, sequence: u64, payload: []const u8, kind: u16) !void {
    var header: [header_size]u8 = undefined;
    var trailer: [trailer_size]u8 = undefined;
    encodeHeader(&header, sequence, @intCast(payload.len), kind);
    encodeTrailer(&trailer, sequence, payload);
    // Ordinary SQL records fit one small, bounded staging buffer. Coalescing
    // their framing avoids three native write calls per synchronous commit.
    // Large transactions retain the streaming path and constant stack bound.
    var small_record: [4096]u8 = undefined;
    if (payload.len <= small_record.len - overhead) {
        @memcpy(small_record[0..header_size], &header);
        @memcpy(small_record[header_size..][0..payload.len], payload);
        @memcpy(small_record[header_size + payload.len ..][0..trailer_size], &trailer);
        try file.appendAll(small_record[0 .. payload.len + overhead]);
    } else {
        try file.appendAll(&header);
        try file.appendAll(payload);
        try file.appendAll(&trailer);
    }
}

fn overlaps(first: usize, first_len: usize, second: usize, second_len: usize) bool {
    return if (first <= second) second - first < first_len else first - second < second_len;
}

/// Append consecutive records of one replayable kind with one stable flush.
/// The caller exclusively owns the writer and supplies the last sequence from
/// recovery or a successful append (zero for an empty log). The used prefix of
/// `storage` must be disjoint from payloads, descriptors and backend state.
/// The records keep their independent framing and replay semantics.
///
/// The backend provides appendAll, sync and poison. appendAll must either
/// write all requested bytes or report an error, and a poisoned backend must
/// refuse further writes. Input errors leave the writer untouched. On an I/O
/// error an unknown prefix may survive and no new sequence is returned. A
/// poisoned writer requires close and recovery before any later write.
pub fn appendBatch(file: anytype, last_sequence: u64, payloads: []const []const u8, kind: u16, storage: []u8) !u64 {
    _ = try kindMask(kind);
    if (payloads.len == 0) return error.EmptyLogBatch;
    if (payloads.len > 0xffffffffffffffff - last_sequence) return error.InvalidSequence;
    var total: usize = 0;
    for (payloads) |payload| {
        if (payload.len == 0 or payload.len > 0xffffffff) return error.InvalidPayloadLength;
        const remaining = storage.len - total;
        if (remaining < overhead or payload.len > remaining - overhead) return error.BatchStorageCapacity;
        total += overhead + payload.len;
    }
    const scratch_start = @intFromPtr(storage.ptr);
    if (overlaps(scratch_start, total, @intFromPtr(payloads.ptr), payloads.len * @sizeOf([]const u8))) return error.AliasedBatchStorage;
    for (payloads) |payload| {
        if (overlaps(scratch_start, total, @intFromPtr(payload.ptr), payload.len)) return error.AliasedBatchStorage;
    }
    var offset: usize = 0;
    var sequence = last_sequence;
    for (payloads) |payload| {
        sequence += 1;
        const end = offset + header_size + payload.len;
        encodeHeader(storage[offset..][0..header_size], sequence, @intCast(payload.len), kind);
        @memcpy(storage[offset + header_size .. end], payload);
        encodeTrailer(storage[end..][0..trailer_size], sequence, payload);
        offset = end + trailer_size;
    }
    errdefer file.poison();
    try file.appendAll(storage[0..total]);
    try file.sync();
    return sequence;
}

fn readExact(file: anytype, offset: u64, bytes: []u8) !void {
    var done: usize = 0;
    while (done < bytes.len) {
        const n = try file.readAt(offset + done, bytes[done..]);
        if (n == 0 or n > bytes.len - done) return error.UnexpectedEndOfLog;
        done += n;
    }
}

fn kindMask(kind: u16) !u32 {
    if (kind == 0 or kind > 31) return error.UnsupportedLogVersion;
    return @as(u32, 1) << @intCast(kind);
}

fn readHeader(file: anytype, offset: u64, accepted_mask: u32) !Frame {
    var header: [header_size]u8 = undefined;
    try readExact(file, offset, &header);
    const expected_crc = get(u32, header[24..28]);
    @memset(header[24..28], 0);
    if (!equal(header[0..8], magic) or checksum(&header) != expected_crc) return error.CorruptLogHeader;
    const kind = get(u16, header[10..12]);
    if (get(u16, header[8..10]) != 1 or (try kindMask(kind)) & accepted_mask == 0) return error.UnsupportedLogVersion;
    if (get(u32, header[28..32]) != 0) return error.CorruptLogHeader;
    const payload_len = get(u32, header[12..16]);
    if (payload_len == 0) return error.InvalidPayloadLength;
    return .{ .offset = offset, .sequence = get(u64, header[16..24]), .kind = kind, .payload_len = payload_len };
}

fn readPayload(file: anytype, frame: Frame, scratch: []u8) ![]u8 {
    const payload = scratch[0..frame.payload_len];
    const start = frame.offset + header_size;
    try readExact(file, start, payload);
    var trailer: [trailer_size]u8 = undefined;
    try readExact(file, start + frame.payload_len, &trailer);
    if (get(u32, trailer[0..4]) != checksum(payload) or !equal(trailer[4..8], commit_magic) or
        get(u64, trailer[8..16]) != frame.sequence) return error.CorruptLogRecord;
    return payload;
}

/// End of the consecutive frames whose headers are intact, from offset 0:
/// where a reader copying a live log should stop. A writer that reserves a
/// zero region ahead (db_file.reserveAhead) keeps appending into bytes
/// past this point while they are read, so a copy of the whole file could
/// see zeros followed by later frames. The last frame counted may still be
/// incomplete; recovery of the copy cuts it. Reads headers only (one per
/// frame); never modifies the file.
pub fn frameEnd(file: anytype, accepted_mask: u32) !u64 {
    const length: u64 = try file.length();
    var at: u64 = 0;
    while (length - at >= header_size) {
        const frame = readHeader(file, at, accepted_mask) catch |err| switch (err) {
            error.CorruptLogHeader => return at,
            else => return err,
        };
        if (frame.byteCount() > length - at) return length;
        at += frame.byteCount();
    }
    return at;
}

/// Re-reads a previously observed frame into caller scratch and checks its
/// offset, kind, sequence, payload length and checksums. Never repairs or
/// modifies the file. The returned payload borrows the scratch buffer.
pub fn readFrame(file: anytype, scratch: []u8, expected: Frame) ![]const u8 {
    const accepted = try kindMask(expected.kind);
    const length: u64 = try file.length();
    if (expected.offset > length or length - expected.offset < header_size) return error.UnexpectedEndOfLog;
    const frame = try readHeader(file, expected.offset, accepted);
    if (frame.sequence == 0 or frame.sequence != expected.sequence) return error.InvalidSequence;
    if (frame.payload_len != expected.payload_len) return error.InvalidPayloadLength;
    if (frame.payload_len > scratch.len) return error.LogPayloadCapacity;
    if (frame.byteCount() > length - frame.offset) return error.UnexpectedEndOfLog;
    return try readPayload(file, frame, scratch);
}

/// Stage a separate WAL from a frozen, live source. Validate each original
/// frame before rewriting its payload. Preserve kinds, lengths and sequence
/// numbers, then flush the destination once. Never repair the source. The
/// destination must be a new unpublished file and is poisoned on failure.
pub fn cloneFrames(
    source: anytype,
    destination: anytype,
    scratch: []u8,
    expected_sequence: u64,
    accepted_mask: u32,
    context: anytype,
    comptime rewrite: anytype,
) !void {
    if (expected_sequence == 0 or accepted_mask & ~@as(u32, 1) == 0) return error.InvalidSequence;
    if (try source.length() < overhead) return error.UnexpectedEndOfLog;
    if (try destination.length() != 0) return error.DestinationNotEmpty;
    const Copy = struct {
        file: @TypeOf(destination),
        owner: @TypeOf(context),

        fn write(self: *@This(), frame: Frame, payload: []u8) !void {
            try rewrite(self.owner, frame, payload);
            try appendFrame(self.file, frame.sequence, payload, frame.kind);
        }
    };
    var copy: Copy = .{ .file = destination, .owner = context };
    errdefer destination.poison();
    const checked = try recoverImpl(source, scratch, &copy, Copy.write, null, accepted_mask, .strict_frame, .{}, .fail_closed);
    if (checked.sequence != expected_sequence) return error.InvalidSequence;
    try destination.sync();
}

/// Where copyFrames stands in a source WAL: the offset of the next frame
/// and the sequence of the last one copied.
pub const CopyCursor = struct { offset: u64, sequence: u64 };

/// Copy frames of a live, append-only source WAL from `cursor` through
/// source sequence `through` to `destination`, each renumbered by `shift`
/// (sequence + shift), without the stable flush: the owner syncs the
/// destination before anything depends on it. Only frames the caller
/// knows complete (`through`, e.g. the source's appended sequence) are
/// read; the source may grow meanwhile. Each frame is checked (header,
/// kind, contiguous sequence, payload checksum) before it is written; a
/// failed write poisons the destination. Returns the frames copied.
pub fn copyFrames(source: anytype, destination: anytype, scratch: []u8, cursor: *CopyCursor, through: u64, shift: u64, accepted_mask: u32) !u64 {
    if (accepted_mask & ~@as(u32, 1) == 0) return error.UnsupportedLogVersion;
    var copied: u64 = 0;
    while (cursor.sequence < through) {
        const frame = try readHeader(source, cursor.offset, accepted_mask);
        if (frame.sequence != cursor.sequence + 1) return error.InvalidSequence;
        if (frame.payload_len > scratch.len) return error.LogPayloadCapacity;
        const payload = try readPayload(source, frame, scratch);
        if (frame.sequence > 0xffffffffffffffff - shift) return error.InvalidSequence;
        const sequence = frame.sequence + shift;
        appendFrame(destination, sequence, payload, frame.kind) catch |err| {
            destination.poison();
            return err;
        };
        cursor.offset += frame.byteCount();
        cursor.sequence = frame.sequence;
        copied += 1;
    }
    return copied;
}

/// scratch bounds transaction bytes and is reused between records. The replay
/// callback must apply each entire batch atomically. Semantic replay failures
/// propagate without repairing or truncating the source. First sequence is 1.
pub fn recover(file: anytype, scratch: []u8, context: anytype, comptime replay: anytype) !Recovery {
    return recoverKind(file, scratch, context, replay, 1);
}

/// Refuses incompatible payload semantics without modifying the original WAL.
pub fn recoverKind(file: anytype, scratch: []u8, context: anytype, comptime replay: anytype, kind: u16) !Recovery {
    return recoverKindPolicy(file, scratch, context, replay, kind, .discard_corrupt_tail);
}

pub fn recoverKindPolicy(file: anytype, scratch: []u8, context: anytype, comptime replay: anytype, kind: u16, comptime policy: CorruptionPolicy) !Recovery {
    return recoverImpl(file, scratch, context, replay, null, try kindMask(kind), .sequence, .{}, policy);
}

/// Like recoverKind, but accepts every kind whose bit is set in accepted_mask
/// (bit k accepts kind k; bit 0 is ignored) and calls
/// replay(context, kind, sequence, payload). Any other kind fails closed with
/// UnsupportedLogVersion before its payload is replayed.
pub fn recoverKinds(file: anytype, scratch: []u8, context: anytype, comptime replay: anytype, accepted_mask: u32) !Recovery {
    if (accepted_mask & ~@as(u32, 1) == 0) return error.UnsupportedLogVersion;
    return recoverImpl(file, scratch, context, replay, null, accepted_mask, .kind, .{}, .discard_corrupt_tail);
}

/// Like recoverKinds, but calls replay(context, frame, payload). A caller
/// may retain the frame coordinates and re-read it inside a later callback
/// using the same scratch, after consuming the current payload.
pub fn recoverFrames(file: anytype, scratch: []u8, context: anytype, comptime replay: anytype, accepted_mask: u32) !Recovery {
    return recoverFramesWithFinish(file, scratch, context, replay, null, accepted_mask);
}

/// Runs the recovery finalizer after the verified frame scan and before any
/// torn-tail repair. A finalizer error leaves the source bytes untouched.
pub fn recoverFramesWithFinish(file: anytype, scratch: []u8, context: anytype, comptime replay: anytype, comptime finish: anytype, accepted_mask: u32) !Recovery {
    return recoverFramesWithFinishPolicy(file, scratch, context, replay, finish, accepted_mask, .discard_corrupt_tail);
}

/// Select corruption handling before replay/truncation; finalizer failures and
/// fail_closed checksum errors leave every source byte unchanged.
pub fn recoverFramesWithFinishPolicy(file: anytype, scratch: []u8, context: anytype, comptime replay: anytype, comptime finish: anytype, accepted_mask: u32, comptime policy: CorruptionPolicy) !Recovery {
    if (accepted_mask & ~@as(u32, 1) == 0) return error.UnsupportedLogVersion;
    return recoverImpl(file, scratch, context, replay, finish, accepted_mask, .frame, .{}, policy);
}

/// Recover a WAL suffix after a durable checkpoint marker. The caller holds
/// exclusive writer ownership and has verified the corresponding snapshot.
/// verify(context, marker, payload) must check that the marker identifies that
/// snapshot before any later frame replays or any torn tail may be repaired.
/// The marker need not use a kind accepted for replay. Its coordinates
/// and the returned valid byte count are absolute within this file.
pub fn recoverAfterFrame(
    file: anytype,
    scratch: []u8,
    marker: Frame,
    context: anytype,
    comptime verify: anytype,
    comptime replay: anytype,
    comptime finish: anytype,
    accepted_mask: u32,
) !Recovery {
    return recoverAfterFramePolicy(file, scratch, marker, context, verify, replay, finish, accepted_mask, .discard_corrupt_tail);
}

pub fn recoverAfterFramePolicy(
    file: anytype,
    scratch: []u8,
    marker: Frame,
    context: anytype,
    comptime verify: anytype,
    comptime replay: anytype,
    comptime finish: anytype,
    accepted_mask: u32,
    comptime policy: CorruptionPolicy,
) !Recovery {
    if (accepted_mask & ~@as(u32, 1) == 0) return error.UnsupportedLogVersion;
    const payload = try readFrame(file, scratch, marker);
    try verify(context, marker, payload);
    // readFrame checked that the complete marker fits in the file length.
    const start: Recovery = .{ .sequence = marker.sequence, .valid_bytes = marker.offset + marker.byteCount() };
    return recoverImpl(file, scratch, context, replay, finish, accepted_mask, .frame, start, policy);
}

const ReplayMode = enum { sequence, kind, frame, strict_frame };

fn recoverImpl(
    file: anytype,
    scratch: []u8,
    context: anytype,
    comptime replay: anytype,
    comptime finish: anytype,
    accepted_mask: u32,
    comptime mode: ReplayMode,
    start: Recovery,
    comptime policy: CorruptionPolicy,
) !Recovery {
    const length: u64 = try file.length();
    if (start.valid_bytes > length) return error.UnexpectedEndOfLog;
    var result = start;
    while (result.valid_bytes < length) {
        const remaining = length - result.valid_bytes;
        if (remaining < header_size) break;
        const frame = readHeader(file, result.valid_bytes, accepted_mask) catch |err| switch (err) {
            // A garbled or zero-filled final header is a torn tail; any later
            // complete frame makes it mid-log corruption, which fails closed.
            error.CorruptLogHeader => {
                if (comptime mode == .strict_frame) return err;
                if (comptime policy == .fail_closed) {
                    var expected: [header_size]u8 = @splat(0);
                    @memcpy(expected[0..8], magic);
                    put(u16, expected[8..10], 1);
                    put(u64, expected[16..24], result.sequence +% 1);
                    const at = result.valid_bytes;
                    const zero = try zeroRunStart(file, at, length);
                    const tear = if (zero == at) at else alignSector(zero);
                    if (tear < length and unwritten(&expected, at, tear)) break;
                    // Torn after its length field: the frame's commit magic,
                    // where that length puts it, lies past the tear (in the
                    // zeros or past the end of the file): never written.
                    if (zero >= at + 16 and tear < length) {
                        var field: [4]u8 = undefined;
                        try readExact(file, at + 12, &field);
                        const commit = at + header_size + get(u32, &field) + 4;
                        if (commit >= tear) break;
                    }
                    return err;
                }
                if (try laterFrame(file, result.valid_bytes + 1, length, result.sequence, accepted_mask, scratch)) return err;
                result.corrupt_tail = true;
                break;
            },
            else => return err,
        };
        if (frame.payload_len > scratch.len) return error.LogPayloadCapacity;
        if (result.sequence == 0xffffffffffffffff or frame.sequence != result.sequence + 1) return error.InvalidSequence;
        if (frame.byteCount() > remaining) break;
        const payload = readPayload(file, frame, scratch) catch |err| switch (err) {
            // A damaged full frame may have been acknowledged before corruption.
            // Only the explicit discard policy treats this as an incomplete tail.
            error.CorruptLogRecord => {
                if (comptime mode == .strict_frame) return err;
                if (comptime policy == .fail_closed) {
                    // Its header reached the disk but its end did not: the
                    // final append was cut, never acknowledged.
                    var expected: [trailer_size]u8 = @splat(0);
                    @memcpy(expected[4..8], commit_magic);
                    put(u64, expected[8..16], frame.sequence);
                    const trailer = frame.offset + frame.byteCount() - trailer_size;
                    const zero = try zeroRunStart(file, frame.offset, length);
                    const tear = alignSector(zero);
                    if (tear >= length or !unwritten(&expected, trailer, tear)) return err;
                    break;
                }
                if (try laterFrame(file, frame.offset + header_size, length, result.sequence, accepted_mask, scratch)) return err;
                result.corrupt_tail = true;
                break;
            },
            else => return err,
        };
        switch (mode) {
            .sequence => try replay(context, frame.sequence, payload),
            .kind => try replay(context, frame.kind, frame.sequence, payload),
            .frame, .strict_frame => try replay(context, frame, payload),
        }
        result.sequence = frame.sequence;
        result.valid_bytes += frame.byteCount();
    }
    if (comptime @TypeOf(finish) != @TypeOf(null)) try finish(context);
    if (result.valid_bytes != length) {
        if (comptime mode == .strict_frame) return error.UnexpectedEndOfLog;
        try file.truncate(result.valid_bytes);
        try file.sync();
        result.truncated_tail = true;
    }
    return result;
}

/// True when the zeros from the tear point `tear` to the end cover a byte of
/// `expected` (laid out at file offset `base`) that must be nonzero. Zero
/// entries of `expected` are bytes whose value is unknown or zero.
fn unwritten(expected: []const u8, base: u64, tear: u64) bool {
    for (expected, 0..) |byte, index| {
        if (byte != 0 and base + index >= tear) return true;
    }
    return false;
}

/// Disk sectors are written whole, so a tear inside an append falls on a
/// 512-byte boundary of the file.
const sector_size: u64 = 512;
fn alignSector(offset: u64) u64 {
    return (offset + sector_size - 1) / sector_size * sector_size;
}

/// The lowest offset in [from, length] from which every byte up to `length`
/// is zero (`length` when the last byte is not). Bounded: one backward pass
/// with a fixed stack window. Never modifies the file.
fn zeroRunStart(file: anytype, from: u64, length: u64) !u64 {
    var window: [4096]u8 = undefined;
    var end = length;
    while (end > from) {
        const want: usize = @intCast(@min(@as(u64, window.len), end - from));
        const at = end - want;
        try readExact(file, at, window[0..want]);
        var index = want;
        while (index > 0) : (index -= 1) {
            if (window[index - 1] != 0) return at + index;
        }
        end = at;
    }
    return from;
}

/// True when a complete, checksum-valid frame (header, payload and trailer,
/// sequence after `sequence`, accepted kind) starts at or after `from`: the
/// damaged record before it is then mid-log corruption, never a torn tail.
/// Bounded: one linear pass over the tail with a fixed stack window; the
/// payload check reuses the recovery scratch (free at this point). A
/// candidate whose payload exceeds scratch counts as a later frame (fail
/// closed). Never modifies the file.
fn laterFrame(file: anytype, from: u64, length: u64, sequence: u64, accepted_mask: u32, scratch: []u8) !bool {
    if (from >= length or length - from < overhead) return false;
    var window: [4096 + header_size]u8 = undefined;
    var at = from;
    while (at < length and length - at >= overhead) {
        const want: usize = @intCast(@min(@as(u64, window.len), length - at));
        try readExact(file, at, window[0..want]);
        // Candidate starts inside this window; the last header_size - 1
        // bytes are re-read as the next window's prefix.
        const starts = want - @min(want, header_size - 1);
        var index: usize = 0;
        while (index < starts) : (index += 1) {
            if (window[index] != magic[0] or index + header_size > want) continue;
            if (!equal(window[index..][0..8], magic)) continue;
            var header: [header_size]u8 = window[index..][0..header_size].*;
            const expected_crc = get(u32, header[24..28]);
            @memset(header[24..28], 0);
            if (checksum(&header) != expected_crc or get(u16, header[8..10]) != 1 or get(u32, header[28..32]) != 0) continue;
            const kind = get(u16, header[10..12]);
            if (kind == 0 or kind > 31 or (@as(u32, 1) << @intCast(kind)) & accepted_mask == 0) continue;
            const candidate: Frame = .{ .offset = at + index, .sequence = get(u64, header[16..24]), .kind = kind, .payload_len = get(u32, header[12..16]) };
            if (candidate.payload_len == 0 or candidate.sequence <= sequence) continue;
            if (candidate.byteCount() > length - candidate.offset) continue;
            if (candidate.payload_len > scratch.len) return true;
            _ = readPayload(file, candidate, scratch) catch |err| switch (err) {
                error.CorruptLogRecord => continue,
                else => return err,
            };
            return true;
        }
        if (want < window.len) break;
        at += starts;
    }
    return false;
}
