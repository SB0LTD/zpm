const std = @import("std");
const log = @import("durable_log");
var assertions: usize = 0;
fn check(ok: bool) !void {
    assertions += 1;
    if (!ok) return error.DurableLogContractFailed;
}
fn testFailClosedRecovery() !void {
    var original: Mock = .{};
    try log.append(&original, 1, "acknowledged first");
    const first = original.len;
    try log.append(&original, 2, "acknowledged last");
    var scratch: [128]u8 = undefined;
    for (0..original.len) |at| {
        for (0..8) |bit| {
            var file = original;
            file.bytes[at] ^= @as(u8, 1) << @intCast(bit);
            const before = file;
            var replay: Replay = .{};
            if (log.recoverKindPolicy(&file, &scratch, &replay, Replay.apply, 1, .fail_closed)) |_| return error.AcknowledgedCorruptionDiscarded else |_| {}
            try check(file.len == before.len and file.stable == before.stable and file.sync_calls == before.sync_calls);
            try check(std.mem.eql(u8, &file.bytes, &before.bytes));
        }
    }
    for (0..original.len + 1) |cut| {
        var file = original;
        file.len = cut;
        var replay: Replay = .{};
        const recovered = try log.recoverKindPolicy(&file, &scratch, &replay, Replay.apply, 1, .fail_closed);
        const expected: usize = if (cut == original.len) 2 else if (cut >= first) 1 else 0;
        try check(recovered.sequence == expected and replay.count == expected and !recovered.corrupt_tail);
        try check(file.len == (if (expected == 2) original.len else if (expected == 1) first else 0));
    }
    const Frames = struct {
        count: usize = 0,
        finished: bool = false,
        fn apply(self: *@This(), frame: log.Frame, payload: []u8) !void {
            try check(frame.sequence == self.count + 1 and payload.len != 0);
            self.count += 1;
        }
        fn finish(self: *@This()) !void { self.finished = true; }
    };
    var file = original;
    file.bytes[file.len - 1] ^= 1;
    var frames: Frames = .{};
    if (log.recoverFramesWithFinishPolicy(&file, &scratch, &frames, Frames.apply, Frames.finish, 2, .fail_closed)) |_| return error.FinalChecksumIgnored else |err| try check(err == error.CorruptLogRecord);
    try check(!frames.finished and frames.count == 1 and file.len == original.len);
}

/// A power cut can persist a WAL's new length before the appended bytes: the
/// final frame then reads as zeros from some point to the end of the file.
/// fail_closed recovers when those zeros cover bytes that must be nonzero
/// (the frame was never written, so never synced or acknowledged), and still
/// refuses any other damage.
fn testZeroTailRecovery() !void {
    var original: Mock = .{};
    try log.append(&original, 1, "acknowledged first");
    const first = original.len;
    var long: [2000]u8 = undefined;
    for (&long, 0..) |*byte, index| byte.* = @intCast(1 + index % 251);
    try log.append(&original, 2, &long);
    const trailer = original.len - log.trailer_size;
    var scratch: [4096]u8 = undefined;
    // Zero bytes past the end (length persisted, nothing written).
    for (1..2 * log.overhead + 600) |extra| {
        var file = original;
        file.len += extra;
        var replay: Replay = .{};
        const recovered = try log.recoverKindPolicy(&file, &scratch, &replay, Replay.apply, 1, .fail_closed);
        try check(recovered.sequence == 2 and replay.count == 2 and !recovered.corrupt_tail and file.len == original.len);
    }
    // The final frame torn at every offset: zero from `cut` to the end.
    var torn: usize = 0;
    for (first..original.len) |cut| {
        var file = original;
        @memset(file.bytes[cut..original.len], 0);
        const changed = !std.mem.eql(u8, file.bytes[0..original.len], original.bytes[0..original.len]);
        // Real tears: where the previous synced append ended, or a sector.
        const real = cut == first or (cut % 512 == 0 and cut <= trailer + 8);
        const before = file;
        var replay: Replay = .{};
        if (log.recoverKindPolicy(&file, &scratch, &replay, Replay.apply, 1, .fail_closed)) |recovered| {
            try check(!recovered.corrupt_tail);
            if (changed) {
                try check(recovered.sequence == 1 and replay.count == 1 and file.len == first);
                torn += 1;
            } else {
                try check(recovered.sequence == 2 and replay.count == 2 and file.len == original.len);
            }
        } else |_| {
            // Refusing is fail-closed; never at a real tear, never repairing.
            try check(changed and !real);
            try check(file.len == before.len and std.mem.eql(u8, &file.bytes, &before.bytes));
        }
    }
    try check(torn >= 5);
    // Nonzero bytes after the zeros: not an unwritten tail, fail closed.
    for ([_]usize{ first, first + 20, first + 100, trailer }) |cut| {
        var file = original;
        @memset(file.bytes[cut..original.len], 0);
        file.bytes[original.len - 1] = 0x5a;
        const before = file;
        var replay: Replay = .{};
        if (log.recoverKindPolicy(&file, &scratch, &replay, Replay.apply, 1, .fail_closed)) |_| return error.GarbledTailDiscarded else |_| {}
        try check(file.len == before.len and std.mem.eql(u8, &file.bytes, &before.bytes));
    }
    // A zeroed frame followed by a valid one is mid-log damage.
    {
        var file = original;
        try log.append(&file, 3, "acknowledged after");
        @memset(file.bytes[first..original.len], 0);
        const before = file;
        var replay: Replay = .{};
        if (log.recoverKindPolicy(&file, &scratch, &replay, Replay.apply, 1, .fail_closed)) |_| return error.MidLogZerosDiscarded else |_| {}
        try check(file.len == before.len and std.mem.eql(u8, &file.bytes, &before.bytes));
    }
    // Payload damage with the trailer intact stays fail-closed.
    {
        var file = original;
        file.bytes[first + log.header_size + 3] ^= 0x10;
        file.len += 64;
        var replay: Replay = .{};
        if (log.recoverKindPolicy(&file, &scratch, &replay, Replay.apply, 1, .fail_closed)) |_| return error.AcknowledgedCorruptionDiscarded else |err| try check(err == error.CorruptLogRecord);
    }
}

const Mock = struct {
    bytes: [8192]u8 = @splat(0),
    len: usize = 0,
    stable: usize = 0,
    fail_after: usize = 8192,
    fail_sync: bool = false,
    fail_read: bool = false,
    read_chunk: usize = 8192,
    write_chunk: usize = 8192,
    fail_truncate: bool = false,
    append_calls: usize = 0,
    write_calls: usize = 0,
    sync_calls: usize = 0,
    poisoned: bool = false,
    pub fn length(self: *Mock) !u64 {
        return self.len;
    }
    pub fn readAt(self: *Mock, offset: u64, out: []u8) !usize {
        if (self.fail_read) return error.InjectedReadFailure;
        const at: usize = @intCast(offset);
        const n = @min(out.len, self.len - @min(at, self.len), self.read_chunk);
        @memcpy(out[0..n], self.bytes[at..][0..n]);
        return n;
    }
    pub fn appendAll(self: *Mock, bytes: []const u8) !void {
        if (self.poisoned) return error.WriterPoisoned;
        self.append_calls += 1;
        var sent: usize = 0;
        while (sent < bytes.len) {
            self.write_calls += 1;
            const available = @min(self.fail_after, self.bytes.len) -| self.len;
            const n = @min(bytes.len - sent, available, self.write_chunk);
            if (n == 0) return error.InjectedDiskFull;
            @memcpy(self.bytes[self.len..][0..n], bytes[sent..][0..n]);
            self.len += n;
            sent += n;
        }
    }
    pub fn sync(self: *Mock) !void {
        if (self.poisoned) return error.WriterPoisoned;
        self.sync_calls += 1;
        if (self.fail_sync) return error.InjectedSyncFailure;
        self.stable = self.len;
    }
    pub fn truncate(self: *Mock, len: u64) !void {
        if (self.fail_truncate) return error.InjectedTruncateFailure;
        self.len = @intCast(len);
    }
    pub fn poison(self: *Mock) void {
        self.poisoned = true;
    }
};
const Replay = struct {
    count: u64 = 0,
    bytes: usize = 0,
    pub fn apply(self: *Replay, sequence: u64, payload: []const u8) !void {
        try check(sequence == self.count + 1 and payload.len > 0);
        self.count = sequence;
        self.bytes += payload.len;
    }
    pub fn fail(_: *Replay, _: u64, _: []const u8) !void {
        return error.InjectedReplayFailure;
    }
};

const positioned_payloads = [_][]const u8{ "ordinary change", "pending writes", "intervening change", "resolve", "next change" };
const positioned_kinds = [_]u16{ 3, 4, 3, 4, 3 };
const accepted_positioned = (@as(u32, 1) << 3) | (@as(u32, 1) << 4);

const PositionedReplay = struct {
    file: *Mock,
    scratch: []u8,
    seen: usize = 0,
    next_offset: u64 = 0,
    pending: ?log.Frame = null,
    reread: bool = false,

    fn apply(self: *PositionedReplay, frame: log.Frame, payload: []const u8) !void {
        try check(frame.sequence == self.seen + 1 and frame.offset == self.next_offset);
        try check(frame.kind == positioned_kinds[self.seen] and frame.payload_len == positioned_payloads[self.seen].len);
        try check(std.mem.eql(u8, payload, positioned_payloads[self.seen]));
        if (self.seen == 1) self.pending = frame;
        if (self.seen == 3) {
            const previous = try log.readFrame(self.file, self.scratch, self.pending.?);
            try check(previous.ptr == self.scratch.ptr and std.mem.eql(u8, previous, positioned_payloads[1]));
            self.reread = true;
        }
        self.next_offset += log.overhead + frame.payload_len;
        self.seen += 1;
    }

    fn applyKinds(self: *PositionedReplay, kind: u16, sequence: u64, payload: []const u8) !void {
        try check(sequence == self.seen + 1 and kind == positioned_kinds[self.seen]);
        try check(std.mem.eql(u8, payload, positioned_payloads[self.seen]));
        self.seen += 1;
    }
};

fn rejectFrame(file: *Mock, scratch: []u8, expected: log.Frame, wanted: anyerror) !void {
    const length = file.len;
    const stable = file.stable;
    if (log.readFrame(file, scratch, expected)) |_| return error.InvalidFrameAccepted else |err| try check(err == wanted);
    try check(file.len == length and file.stable == stable);
}

const EndOfAddressSpace = struct {
    header: [log.header_size]u8,
    const offset = std.math.maxInt(u64) - log.header_size;

    pub fn length(_: *EndOfAddressSpace) !u64 {
        return std.math.maxInt(u64);
    }

    pub fn readAt(self: *EndOfAddressSpace, at: u64, out: []u8) !usize {
        if (at != offset or out.len != self.header.len) return error.UnexpectedPayloadRead;
        @memcpy(out, &self.header);
        return self.header.len;
    }
};

fn rewriteIdentity(_: void, frame: log.Frame, payload: []u8) !void {
    if (frame.sequence == 1) payload[0] = 'z';
}

fn testClone() !void {
    var source: Mock = .{};
    try log.append(&source, 1, "aaa");
    try log.append(&source, 2, "bbb");
    var scratch: [64]u8 = undefined;
    var cloned: Mock = .{};
    const all = @as(u32, 1) << 1;
    try log.cloneFrames(&source, &cloned, &scratch, 2, all, {}, rewriteIdentity);
    const first: log.Frame = .{ .offset = 0, .sequence = 1, .kind = 1, .payload_len = 3 };
    try check(std.mem.eql(u8, try log.readFrame(&source, &scratch, first), "aaa"));
    try check(std.mem.eql(u8, try log.readFrame(&cloned, &scratch, first), "zaa"));
    try check(cloned.sync_calls == 1 and cloned.stable == cloned.len and cloned.len == source.len);
    if (log.cloneFrames(&source, &cloned, &scratch, 2, all, {}, rewriteIdentity)) return error.InvalidFrameAccepted else |err|
        try check(err == error.DestinationNotEmpty and !cloned.poisoned);
    source.len -= 1;
    const original = source;
    cloned = .{};
    if (log.cloneFrames(&source, &cloned, &scratch, 2, all, {}, rewriteIdentity)) return error.InvalidFrameAccepted else |err|
        try check(err == error.UnexpectedEndOfLog and cloned.poisoned and cloned.sync_calls == 0);
    try check(source.len == original.len and source.stable == original.stable and
        std.mem.eql(u8, source.bytes[0..], original.bytes[0..]) and !source.poisoned);
    source.len += 1;
    source.bytes[source.len - 1] ^= 1;
    cloned = .{};
    if (log.cloneFrames(&source, &cloned, &scratch, 2, all, {}, rewriteIdentity)) return error.InvalidFrameAccepted else |err|
        try check(err == error.CorruptLogRecord and cloned.poisoned and cloned.sync_calls == 0);
    source.bytes[source.len - 1] ^= 1;
    cloned = .{ .fail_sync = true };
    if (log.cloneFrames(&source, &cloned, &scratch, 2, all, {}, rewriteIdentity)) return error.InvalidFrameAccepted else |err|
        try check(err == error.InjectedSyncFailure and cloned.poisoned and cloned.stable == 0);
}

/// Copying the tail of a live WAL into a new one, renumbered after an
/// anchor, in steps while the source grows.
fn testCopyFrames() !void {
    var source: Mock = .{};
    const change = @as(u32, 1) << 3;
    try log.appendKind(&source, 7, "anchor", 5);
    try log.appendKind(&source, 8, "first", 3);
    const cut = source.len;
    try log.appendKind(&source, 9, "second", 3);
    try log.appendKind(&source, 10, "third", 3);
    var scratch: [64]u8 = undefined;
    var copy: Mock = .{};
    try log.appendKind(&copy, 9, "new anchor", 5);
    var cursor: log.CopyCursor = .{ .offset = cut, .sequence = 8 };
    try check(try log.copyFrames(&source, &copy, &scratch, &cursor, 9, 1, change) == 1);
    try check(cursor.sequence == 9 and copy.sync_calls == 1);
    // The source grows; frames up to the appended sequence follow.
    try log.appendKind(&source, 11, "fourth", 3);
    try check(try log.copyFrames(&source, &copy, &scratch, &cursor, 11, 1, change) == 2);
    try check(try log.copyFrames(&source, &copy, &scratch, &cursor, 11, 1, change) == 0);
    try check(cursor.offset == source.len and copy.sync_calls == 1);
    const marker: log.Frame = .{ .offset = 0, .sequence = 9, .kind = 5, .payload_len = 10 };
    var seen: CopiedSuffix = .{};
    const recovered = try log.recoverAfterFrame(&copy, &scratch, marker, &seen, CopiedSuffix.verify, CopiedSuffix.apply, null, change);
    try check(recovered.sequence == 12 and seen.count == 3 and std.mem.eql(u8, seen.last[0..seen.last_len], "fourth"));
    // A damaged or out-of-order source frame is refused, nothing written.
    var damaged = source;
    damaged.bytes[damaged.len - 20] ^= 1;
    var target: Mock = .{};
    cursor = .{ .offset = cut, .sequence = 8 };
    if (log.copyFrames(&damaged, &target, &scratch, &cursor, 11, 1, change)) |_| return error.DamagedFrameCopied else |err|
        try check(err == error.CorruptLogRecord and cursor.sequence == 10);
    cursor = .{ .offset = cut, .sequence = 7 };
    target = .{};
    if (log.copyFrames(&source, &target, &scratch, &cursor, 11, 1, change)) |_| return error.GapCopied else |err|
        try check(err == error.InvalidSequence and target.len == 0);
    cursor = .{ .offset = cut, .sequence = 8 };
    target = .{ .fail_after = 10 };
    if (log.copyFrames(&source, &target, &scratch, &cursor, 11, 1, change)) |_| return error.FailedWriteAccepted else |err|
        try check(err == error.InjectedDiskFull and target.poisoned and cursor.sequence == 8);
}

const CopiedSuffix = struct {
    count: usize = 0,
    last: [16]u8 = undefined,
    last_len: usize = 0,
    fn verify(_: *CopiedSuffix, _: log.Frame, payload: []const u8) !void {
        try check(std.mem.eql(u8, payload, "new anchor"));
    }
    fn apply(self: *CopiedSuffix, _: log.Frame, payload: []const u8) !void {
        self.count += 1;
        @memcpy(self.last[0..payload.len], payload);
        self.last_len = payload.len;
    }
};

fn testPositionedFrames() !void {
    var original: Mock = .{};
    for (positioned_payloads, positioned_kinds, 1..) |payload, kind, seq| try log.appendKind(&original, seq, payload, kind);
    var file = original;
    file.read_chunk = 1;
    var scratch: [64]u8 = undefined;
    var replay: PositionedReplay = .{ .file = &file, .scratch = &scratch };
    const recovered = try log.recoverFrames(&file, &scratch, &replay, PositionedReplay.apply, accepted_positioned);
    try check(replay.reread and replay.seen == 5 and replay.next_offset == original.len);
    try check(recovered.sequence == 5 and recovered.valid_bytes == original.len and !recovered.truncated_tail);
    const pending = replay.pending.?;

    replay.seen = 0;
    const mixed = try log.recoverKinds(&file, &scratch, &replay, PositionedReplay.applyKinds, accepted_positioned);
    try check(mixed.sequence == 5 and replay.seen == 5);
    try check(std.mem.eql(u8, try log.readFrame(&file, &scratch, pending), positioned_payloads[1]));

    var wrong = pending;
    wrong.kind = 3;
    try rejectFrame(&file, &scratch, wrong, error.UnsupportedLogVersion);
    wrong.kind = 32;
    try rejectFrame(&file, &scratch, wrong, error.UnsupportedLogVersion);
    wrong = pending;
    wrong.sequence += 1;
    try rejectFrame(&file, &scratch, wrong, error.InvalidSequence);
    wrong = pending;
    wrong.payload_len += 1;
    try rejectFrame(&file, &scratch, wrong, error.InvalidPayloadLength);
    wrong = pending;
    wrong.offset = std.math.maxInt(u64);
    try rejectFrame(&file, &scratch, wrong, error.UnexpectedEndOfLog);
    try rejectFrame(&file, scratch[0..1], pending, error.LogPayloadCapacity);

    const at: usize = @intCast(pending.offset);
    const frame_end = at + log.overhead + pending.payload_len;
    for (at..frame_end) |cut| {
        file = original;
        file.len = cut;
        try rejectFrame(&file, &scratch, pending, error.UnexpectedEndOfLog);
    }
    file = original;
    file.bytes[at + 10] ^= 1;
    try rejectFrame(&file, &scratch, pending, error.CorruptLogHeader);
    file = original;
    file.bytes[at + log.header_size] ^= 1;
    try rejectFrame(&file, &scratch, pending, error.CorruptLogRecord);
    file = original;
    file.bytes[frame_end - 1] ^= 1;
    try rejectFrame(&file, &scratch, pending, error.CorruptLogRecord);

    var near_end: EndOfAddressSpace = .{ .header = original.bytes[at..][0..log.header_size].* };
    wrong = pending;
    wrong.offset = EndOfAddressSpace.offset;
    if (log.readFrame(&near_end, &scratch, wrong)) |_| return error.OverflowingFrameAccepted else |err| try check(err == error.UnexpectedEndOfLog);

    file = original;
    file.len -= 1;
    replay = .{ .file = &file, .scratch = &scratch };
    const repaired = try log.recoverFrames(&file, &scratch, &replay, PositionedReplay.apply, accepted_positioned);
    try check(repaired.truncated_tail and repaired.sequence == 4 and replay.reread);
    try check(file.len == original.len - log.overhead - positioned_payloads[4].len and file.stable == file.len);
}

fn rejectBatch(file: *Mock, sequence: u64, payloads: []const []const u8, kind: u16, storage: []u8, wanted: anyerror) !void {
    if (log.appendBatch(file, sequence, payloads, kind, storage)) |_| return error.InvalidBatchAccepted else |err| try check(err == wanted);
}

fn testAppendBatch() !void {
    const payloads = [_][]const u8{ "alpha", "\x00beta", "gamma" };
    var original: Mock = .{};
    try log.appendKind(&original, 1, "prefix", 3);
    const prefix = original.len;
    const golden = "RAMSQLW1\x01\x00\x03\x00\x06\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00" ++
        "\x8d\x05\x33\xef\x00\x00\x00\x00prefix\x8e\x86\xb1\x93CMIT\x01\x00\x00\x00\x00\x00\x00\x00";
    try check(std.mem.eql(u8, original.bytes[0..prefix], golden));
    var sequential = original;
    var boundaries: [4]usize = .{ prefix, 0, 0, 0 };
    for (payloads, 2..) |payload, sequence| {
        try log.appendKind(&sequential, sequence, payload, 3);
        boundaries[sequence - 1] = sequential.len;
    }
    const needed = sequential.len - prefix;
    var storage: [256]u8 = undefined;
    var file = original;
    file.write_chunk = 7;
    try check(try log.appendBatch(&file, 1, &payloads, 3, storage[0..needed]) == 4);
    try check(file.append_calls == original.append_calls + 1 and file.sync_calls == original.sync_calls + 1);
    try check(file.write_calls > original.write_calls + 1);
    try check(file.len == sequential.len and file.stable == file.len and !file.poisoned);
    try check(std.mem.eql(u8, file.bytes[0..file.len], sequential.bytes[0..sequential.len]));
    try log.appendKind(&file, 5, "after group", 3);
    var scratch: [128]u8 = undefined;
    var replay: Replay = .{};
    const recovered = try log.recoverKind(&file, &scratch, &replay, Replay.apply, 3);
    try check(recovered.sequence == 5 and !recovered.truncated_tail and replay.count == 5);

    // Reject every preflight error without modifying a byte or entering I/O.
    file = original;
    try rejectBatch(&file, 1, &.{}, 3, &storage, error.EmptyLogBatch);
    try rejectBatch(&file, 1, &payloads, 0, &storage, error.UnsupportedLogVersion);
    try rejectBatch(&file, 1, &payloads, 32, &storage, error.UnsupportedLogVersion);
    try rejectBatch(&file, 0xfffffffffffffffe, &payloads, 3, &storage, error.InvalidSequence);
    try rejectBatch(&file, 1, &.{ "valid", "" }, 3, &storage, error.InvalidPayloadLength);
    try rejectBatch(&file, 1, &payloads, 3, storage[0 .. needed - 1], error.BatchStorageCapacity);
    try rejectBatch(&file, 1, &.{ "disjoint", storage[0..1] }, 3, &storage, error.AliasedBatchStorage);
    var descriptors: [8][]const u8 = @splat("valid");
    try rejectBatch(&file, 1, descriptors[0..1], 3, std.mem.asBytes(&descriptors), error.AliasedBatchStorage);
    try check(file.append_calls == original.append_calls and file.sync_calls == original.sync_calls and !file.poisoned);
    try check(file.len == prefix and std.mem.eql(u8, &file.bytes, &original.bytes));

    // The old recovery path recovers only the complete prefix at every cut.
    for (0..needed) |cut| {
        file = original;
        file.fail_after = prefix + cut;
        file.write_chunk = 5;
        try rejectBatch(&file, 1, &payloads, 3, &storage, error.InjectedDiskFull);
        try check(file.poisoned and file.sync_calls == original.sync_calls and file.stable == prefix);
        try rejectBatch(&file, 1, &payloads, 3, &storage, error.WriterPoisoned);
        try check(file.len == prefix + cut and file.append_calls == original.append_calls + 1);
        var reopened = file;
        reopened.poisoned = false;
        reopened.fail_after = reopened.bytes.len;
        var complete: usize = 0;
        for (boundaries, 0..) |end, index| if (end <= file.len) { complete = index; };
        replay = .{};
        const prefix_recovery = try log.recoverKind(&reopened, &scratch, &replay, Replay.apply, 3);
        try check(prefix_recovery.sequence == complete + 1 and reopened.len == boundaries[complete]);
        try check(prefix_recovery.truncated_tail == (file.len != reopened.len));
    }
    file = original;
    file.fail_sync = true;
    try rejectBatch(&file, 1, &payloads, 3, &storage, error.InjectedSyncFailure);
    try check(file.poisoned and file.sync_calls == original.sync_calls + 1 and file.stable == prefix);
    try rejectBatch(&file, 1, &payloads, 3, &storage, error.WriterPoisoned);
    // A complete but unacknowledged group may have survived the flush error.
    var reopened = file;
    reopened.poisoned = false;
    reopened.fail_sync = false;
    replay = .{};
    const uncertain = try log.recoverKind(&reopened, &scratch, &replay, Replay.apply, 3);
    try check(uncertain.sequence == 4 and !uncertain.truncated_tail and replay.count == 4);
}

const checkpoint_marker = "snapshot generation 7";
const checkpoint_kind: u16 = 7;
const checkpoint_suffix_kinds = @as(u32, 1) << 3;

const CheckpointReplay = struct {
    expected: []const u8 = checkpoint_marker,
    sequence: u64 = 0,
    next_offset: u64 = 0,
    replayed: usize = 0,
    verified: bool = false,
    finished: bool = false,
    reject_finish: bool = false,

    fn verify(self: *CheckpointReplay, marker: log.Frame, payload: []const u8) !void {
        if (!std.mem.eql(u8, payload, self.expected)) return error.CheckpointMismatch;
        self.verified = true;
        self.sequence = marker.sequence;
        self.next_offset = marker.offset + log.overhead + marker.payload_len;
    }

    fn apply(self: *CheckpointReplay, frame: log.Frame, payload: []const u8) !void {
        try check(self.verified and !self.finished and frame.kind == 3);
        try check(frame.sequence == self.sequence + 1 and frame.offset == self.next_offset);
        try check(std.mem.eql(u8, payload, "committed change"));
        self.sequence = frame.sequence;
        self.next_offset += log.overhead + frame.payload_len;
        self.replayed += 1;
    }

    fn finish(self: *CheckpointReplay) !void {
        if (self.reject_finish) return error.InjectedFinalizerFailure;
        try check(self.verified);
        self.finished = true;
    }
};

fn rejectCheckpoint(file: *Mock, scratch: []u8, marker: log.Frame, replay: *CheckpointReplay, wanted: anyerror) !void {
    const before = file.*;
    if (log.recoverAfterFrame(file, scratch, marker, replay, CheckpointReplay.verify, CheckpointReplay.apply, CheckpointReplay.finish, checkpoint_suffix_kinds)) |_|
        return error.BadCheckpointAccepted
    else |err| try check(err == wanted);
    try check(file.len == before.len and file.stable == before.stable and std.mem.eql(u8, &file.bytes, &before.bytes));
    try check(!replay.finished);
}

fn testCheckpointSuffix() !void {
    for ([_]bool{ false, true }) |prefix| {
        var original: Mock = .{ .read_chunk = 1 };
        if (prefix) try log.appendKind(&original, 1, "covered history", 3);
        const marker: log.Frame = .{ .offset = original.len, .sequence = 2, .kind = checkpoint_kind, .payload_len = checkpoint_marker.len };
        try log.appendKind(&original, marker.sequence, checkpoint_marker, marker.kind);
        const end_of_marker = original.len;
        try log.appendKind(&original, 3, "committed change", 3);
        const end_of_first = original.len;
        try log.appendKind(&original, 4, "committed change", 3);

        var scratch: [64]u8 = undefined;
        var replay: CheckpointReplay = .{};
        var file = original;
        const all = try log.recoverAfterFrame(&file, &scratch, marker, &replay, CheckpointReplay.verify, CheckpointReplay.apply, CheckpointReplay.finish, checkpoint_suffix_kinds);
        try check(all.sequence == 4 and all.valid_bytes == original.len and !all.truncated_tail);
        try check(replay.verified and replay.finished and replay.replayed == 2 and file.stable == original.stable);

        file = original;
        file.len -= 1;
        replay = .{ .expected = "different checkpoint" };
        try rejectCheckpoint(&file, &scratch, marker, &replay, error.CheckpointMismatch);
        try check(!replay.verified and replay.replayed == 0);

        replay = .{ .reject_finish = true };
        try rejectCheckpoint(&file, &scratch, marker, &replay, error.InjectedFinalizerFailure);
        try check(replay.verified and replay.replayed == 1);

        replay = .{};
        const repaired = try log.recoverAfterFrame(&file, &scratch, marker, &replay, CheckpointReplay.verify, CheckpointReplay.apply, CheckpointReplay.finish, checkpoint_suffix_kinds);
        try check(repaired.truncated_tail and repaired.sequence == 3 and repaired.valid_bytes == end_of_first);
        try check(replay.finished and replay.replayed == 1 and file.len == end_of_first and file.stable == file.len);

        file = original;
        file.len = end_of_marker - 1;
        replay = .{};
        try rejectCheckpoint(&file, &scratch, marker, &replay, error.UnexpectedEndOfLog);
        try check(!replay.verified and replay.replayed == 0);

        file = original;
        file.bytes[@as(usize, @intCast(marker.offset)) + log.header_size] ^= 1;
        replay = .{};
        try rejectCheckpoint(&file, &scratch, marker, &replay, error.CorruptLogRecord);
        try check(!replay.verified);

        // A garbled final record is a torn tail (RB-17): it is discarded
        // after the verified prefix, exactly as a short final record is.
        file = original;
        file.bytes[end_of_first + log.header_size] ^= 1;
        replay = .{};
        const garbled = try log.recoverAfterFrame(&file, &scratch, marker, &replay, CheckpointReplay.verify, CheckpointReplay.apply, CheckpointReplay.finish, checkpoint_suffix_kinds);
        try check(garbled.truncated_tail and garbled.corrupt_tail and garbled.sequence == 3 and garbled.valid_bytes == end_of_first);
        try check(replay.verified and replay.finished and replay.replayed == 1 and file.len == end_of_first);

        // The fail-closed owner refuses the same checksum damage, including
        // after a verified checkpoint, without finalization or source mutation.
        file = original;
        file.bytes[end_of_first + log.header_size] ^= 1;
        const damaged = file;
        replay = .{};
        if (log.recoverAfterFramePolicy(&file, &scratch, marker, &replay, CheckpointReplay.verify, CheckpointReplay.apply, CheckpointReplay.finish, checkpoint_suffix_kinds, .fail_closed)) |_| return error.CheckpointCorruptionDiscarded else |err| try check(err == error.CorruptLogRecord);
        try check(replay.verified and !replay.finished and replay.replayed == 1);
        try check(file.len == damaged.len and std.mem.eql(u8, &file.bytes, &damaged.bytes));
        file = original;
        file.len -= 1;
        replay = .{};
        const incomplete = try log.recoverAfterFramePolicy(&file, &scratch, marker, &replay, CheckpointReplay.verify, CheckpointReplay.apply, CheckpointReplay.finish, checkpoint_suffix_kinds, .fail_closed);
        try check(incomplete.truncated_tail and !incomplete.corrupt_tail and file.len == end_of_first and replay.finished);

        // The same damage before a valid later record is mid-log corruption.
        file = original;
        file.bytes[end_of_marker + log.header_size] ^= 1;
        replay = .{};
        try rejectCheckpoint(&file, &scratch, marker, &replay, error.CorruptLogRecord);
        try check(replay.verified and replay.replayed == 0);

        file = original;
        file.len = end_of_marker;
        try log.appendKind(&file, 4, "committed change", 3);
        replay = .{};
        try rejectCheckpoint(&file, &scratch, marker, &replay, error.InvalidSequence);
        try check(replay.verified and replay.replayed == 0);
    }
}

fn referenceChecksum(bytes: []const u8) u32 {
    var crc: u32 = 0xffffffff;
    for (bytes) |byte| {
        crc ^= byte;
        for (0..8) |_| crc = (crc >> 1) ^ (if (crc & 1 != 0) @as(u32, 0xedb88320) else 0);
    }
    return ~crc;
}

pub fn main(init: std.process.Init) !void {
    try testCopyFrames();
    try check(log.checksum("123456789") == 0xcbf43926);
    // Slicing-by-8 (PERF-19) keeps the format's CRC-32 values bit for bit,
    // at every length and alignment.
    var crc_input: [517]u8 = undefined;
    var crc_state: u32 = 0x12345678;
    for (&crc_input) |*byte| {
        crc_state = crc_state *% 1103515245 +% 12345;
        byte.* = @truncate(crc_state >> 16);
    }
    for (0..crc_input.len + 1) |length| {
        try check(log.checksum(crc_input[0..length]) == referenceChecksum(crc_input[0..length]));
        if (length > 3) try check(log.checksum(crc_input[3..length]) == referenceChecksum(crc_input[3..length]));
    }
    // Group commit writes a complete frame without a stable flush; the
    // owner's later sync makes it durable and recovery replays it.
    {
        var unsynced: Mock = .{};
        try log.appendKindUnsynced(&unsynced, 1, "first", 1);
        try log.appendKindUnsynced(&unsynced, 2, "second", 1);
        try check(unsynced.sync_calls == 0 and unsynced.stable == 0);
        try unsynced.sync();
        var unsynced_scratch: [64]u8 = undefined;
        var unsynced_replay: Replay = .{};
        const recovered_unsynced = try log.recover(&unsynced, &unsynced_scratch, &unsynced_replay, Replay.apply);
        try check(recovered_unsynced.sequence == 2 and unsynced_replay.count == 2 and !recovered_unsynced.truncated_tail);
        if (log.appendKindUnsynced(&unsynced, 0, "x", 1)) |_| return error.InvalidSequenceAccepted else |err| try check(err == error.InvalidSequence);
    }
    try testPositionedFrames();
    try testClone();
    try testAppendBatch();
    try testCheckpointSuffix();
    try testFailClosedRecovery();
    try testZeroTailRecovery();
    // Exact staging boundary and streaming fallback retain identical framing,
    // CRCs, replay payloads and stable-storage acknowledgement.
    var staged_payload: [4096]u8 = @splat('a');
    for ([_]usize{ 1, 4048, 4049, 4096 }) |length| {
        var staged: Mock = .{};
        try log.append(&staged, 1, staged_payload[0..length]);
        try check(staged.append_calls == (if (length <= 4048) @as(usize, 1) else 3));
        try check(staged.len == length + log.overhead and staged.stable == staged.len);
        var staged_scratch: [4096]u8 = undefined;
        var staged_replay: Replay = .{};
        const result = try log.recover(&staged, &staged_scratch, &staged_replay, Replay.apply);
        try check(result.sequence == 1 and staged_replay.bytes == length and !result.truncated_tail);
        try check(std.mem.eql(u8, staged_scratch[0..length], staged_payload[0..length]));
    }
    var original: Mock = .{};
    var boundaries: [4]usize = .{ 0, 0, 0, 0 };
    for ([_][]const u8{ "CREATE TABLE test (id INTEGER)", "INSERT INTO test VALUES (1)", "UPDATE test SET id = 2" }, 0..) |payload, i| {
        try log.append(&original, i + 1, payload);
        boundaries[i + 1] = original.len;
        try check(original.stable == original.len);
    }
    var scratch: [256]u8 = undefined;
    var replay: Replay = .{};
    const recovered = try log.recover(&original, &scratch, &replay, Replay.apply);
    try check(recovered.sequence == 3 and !recovered.truncated_tail and recovered.valid_bytes == original.len);
    // Every byte cutoff, including headers, payloads and commit trailers.
    for (0..original.len + 1) |cut| {
        var file = original;
        file.len = cut;
        replay = .{};
        const result = try log.recover(&file, &scratch, &replay, Replay.apply);
        var expected: usize = 0;
        for (boundaries, 0..) |end, i| {
            if (end <= cut) expected = i;
        }
        try check(result.sequence == expected and replay.count == expected);
        try check(file.len == boundaries[expected] and result.valid_bytes == file.len);
        try check(result.truncated_tail == (cut != file.len));
    }
    // A bit flip in any record followed by a valid record is mid-log
    // corruption and never accepted. One in the final record is a garbled
    // torn tail (RB-17): only that record is discarded, and it is reported.
    for (0..original.len) |at| {
        for (0..8) |bit| {
            var file = original;
            file.bytes[at] ^= @as(u8, 1) << @intCast(bit);
            replay = .{};
            if (at < boundaries[2]) {
                if (log.recover(&file, &scratch, &replay, Replay.apply)) |_| return error.CorruptionAccepted else |_| {}
                try check(file.len == original.len);
            } else {
                const torn = try log.recover(&file, &scratch, &replay, Replay.apply);
                try check(torn.sequence == 2 and torn.truncated_tail and torn.corrupt_tail and replay.count == 2);
                try check(file.len == boundaries[2] and torn.valid_bytes == boundaries[2] and file.stable == file.len);
            }
        }
    }
    // Zero-filled tails (a never-written extent after power loss) of any
    // length, and a fully zeroed final record, are torn tails.
    for ([_]usize{ log.header_size, log.overhead, 200 }) |zeros| {
        var file = original;
        @memset(file.bytes[original.len..][0..zeros], 0);
        file.len = original.len + zeros;
        replay = .{};
        const torn = try log.recover(&file, &scratch, &replay, Replay.apply);
        try check(torn.sequence == 3 and torn.truncated_tail and torn.corrupt_tail and file.len == original.len);
    }
    {
        var file = original;
        @memset(file.bytes[boundaries[2]..original.len], 0);
        replay = .{};
        const torn = try log.recover(&file, &scratch, &replay, Replay.apply);
        try check(torn.sequence == 2 and torn.corrupt_tail and file.len == boundaries[2]);
        // A zeroed payload under a valid header is a garbled final record.
        file = original;
        @memset(file.bytes[boundaries[2] + log.header_size .. original.len - log.trailer_size], 0);
        replay = .{};
        const zeroed = try log.recover(&file, &scratch, &replay, Replay.apply);
        try check(zeroed.sequence == 2 and zeroed.corrupt_tail and file.len == boundaries[2]);
        // Garbage before a valid, complete later frame fails closed, even
        // when the frame no longer starts at a record boundary.
        file = original;
        const tail_len = original.len - boundaries[2];
        std.mem.copyBackwards(u8, file.bytes[boundaries[2] + 40 ..][0..tail_len], original.bytes[boundaries[2]..][0..tail_len]);
        @memset(file.bytes[boundaries[2]..][0..40], 0);
        file.len = original.len + 40;
        const shifted = file;
        replay = .{};
        if (log.recover(&file, &scratch, &replay, Replay.apply)) |_| return error.MidLogCorruptionAccepted else |err| try check(err == error.CorruptLogHeader);
        try check(file.len == shifted.len and std.mem.eql(u8, &file.bytes, &shifted.bytes));
    }
    // Disk full/short write at every append boundary, then reopen/recover.
    const payload = "INSERT INTO test VALUES (3)";
    for (0..log.overhead + payload.len) |fail_at| {
        var file = original;
        file.fail_after = file.len + fail_at;
        if (log.append(&file, 4, payload)) |_| return error.DiskFullIgnored else |err| try check(err == error.InjectedDiskFull);
        file.fail_after = file.bytes.len;
        replay = .{};
        const result = try log.recover(&file, &scratch, &replay, Replay.apply);
        try check(result.sequence == 3 and file.len == original.len and file.stable == original.len);
    }
    var file = original;
    file.fail_sync = true;
    if (log.append(&file, 4, payload)) |_| return error.SyncFailureIgnored else |err| try check(err == error.InjectedSyncFailure);
    try check(file.stable == original.len); // No successful durable acknowledgement.
    file.fail_sync = false;
    replay = .{};
    const uncertain = try log.recover(&file, &scratch, &replay, Replay.apply);
    try check(uncertain.sequence == 4); // An uncertain commit is resolved by restart.
    file = original;
    file.read_chunk = 1;
    replay = .{};
    _ = try log.recover(&file, &scratch, &replay, Replay.apply);
    try check(replay.count == 3);
    file.fail_read = true;
    if (log.recover(&file, &scratch, &replay, Replay.apply)) |_| return error.ReadFailureIgnored else |err| try check(err == error.InjectedReadFailure);
    file = original;
    if (log.recover(&file, &scratch, &replay, Replay.fail)) |_| return error.ReplayFailureIgnored else |err| try check(err == error.InjectedReplayFailure);
    try check(file.len == original.len);
    var small: [4]u8 = undefined;
    if (log.recover(&file, &small, &replay, Replay.apply)) |_| return error.CapacityIgnored else |err| try check(err == error.LogPayloadCapacity);
    file.len -= 1;
    file.fail_truncate = true;
    replay = .{};
    if (log.recover(&file, &scratch, &replay, Replay.apply)) |_| return error.TruncateFailureIgnored else |err| try check(err == error.InjectedTruncateFailure);
    file = original;
    file.len -= 1;
    file.fail_sync = true;
    replay = .{};
    if (log.recover(&file, &scratch, &replay, Replay.apply)) |_| return error.RepairSyncFailureIgnored else |err| try check(err == error.InjectedSyncFailure);
    try check(file.len == boundaries[2]);
    // Removing a whole middle record still fails sequence validation, even
    // though the remaining header/payload checksums are individually valid.
    file = original;
    const last_len = original.len - boundaries[2];
    @memcpy(file.bytes[boundaries[1]..][0..last_len], original.bytes[boundaries[2]..][0..last_len]);
    file.len = boundaries[1] + last_len;
    replay = .{};
    if (log.recover(&file, &scratch, &replay, Replay.apply)) |_| return error.MissingRecordIgnored else |err| try check(err == error.InvalidSequence);
    // One-byte reads returning premature EOF fail without destructive repair.
    file = original;
    file.read_chunk = 0;
    replay = .{};
    if (log.recover(&file, &scratch, &replay, Replay.apply)) |_| return error.PrematureReadEndIgnored else |err| try check(err == error.UnexpectedEndOfLog);
    try check(file.len == original.len);
    file = .{};
    try log.append(&file, 2, payload);
    replay = .{};
    if (log.recover(&file, &scratch, &replay, Replay.apply)) |_| return error.SequenceGapIgnored else |err| try check(err == error.InvalidSequence);
    file = .{};
    if (log.append(&file, 0, payload)) |_| return error.InvalidSequenceAccepted else |err| try check(err == error.InvalidSequence);
    if (log.append(&file, 1, "")) |_| return error.EmptyPayloadAccepted else |err| try check(err == error.InvalidPayloadLength);
    file = .{};
    try log.appendKind(&file, 1, payload, 2);
    const versioned = file;
    replay = .{};
    if (log.recover(&file, &scratch, &replay, Replay.apply)) |_| return error.PayloadVersionIgnored else |err| try check(err == error.UnsupportedLogVersion);
    try check(replay.count == 0 and file.len == versioned.len and std.mem.eql(u8, &file.bytes, &versioned.bytes));
    const versioned_recovery = try log.recoverKind(&file, &scratch, &replay, Replay.apply, 2);
    try check(versioned_recovery.sequence == 1 and replay.count == 1 and file.stable == file.len);
    if (log.appendKind(&file, 2, payload, 0)) |_| return error.ZeroKindAccepted else |err| try check(err == error.UnsupportedLogVersion);
    try log.appendKind(&file, 2, payload, 1);
    const mixed = file;
    replay = .{};
    if (log.recoverKind(&file, &scratch, &replay, Replay.apply, 2)) |_| return error.MixedPayloadVersionsAccepted else |err| try check(err == error.UnsupportedLogVersion);
    try check(file.len == mixed.len and std.mem.eql(u8, &file.bytes, &mixed.bytes));
    var report_buf: [160]u8 = undefined;
    const report = try std.fmt.bufPrint(&report_buf, "{{\"suite\":\"durable_log\",\"pass\":true,\"assertions\":{d}}}\n", .{assertions});
    try std.Io.File.stdout().writeStreamingAll(init.io, report);
}
