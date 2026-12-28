//! Distributed reader exclusion, queued-writer admission, cooperative yields
//! and per-worker activity. Native workers exercise real publication/reuse.
const std = @import("std");
const threads = @import("worker_thread");
const Gate = threads.ReaderSlotGate(8);
var gate: Gate = .init(6);
var go: std.atomic.Value(bool) = .init(false);
var failed: std.atomic.Value(bool) = .init(false);
var active_readers: std.atomic.Value(u32) = .init(0);
var active_writer: std.atomic.Value(bool) = .init(false);
var reads: std.atomic.Value(u32) = .init(0);
var value: u64 = 0;
var inverse: u64 = ~@as(u64, 0);
var yielded_reader: std.atomic.Value(bool) = .init(false);
const Owner = struct { slot: usize };

fn reader(raw: ?*anyopaque) void {
    const owner: *const Owner = @ptrCast(@alignCast(raw.?));
    while (!go.load(.acquire)) std.atomic.spinLoopHint();
    for (0..2000) |_| {
        gate.lockRead(owner.slot);
        _ = active_readers.fetchAdd(1, .acq_rel);
        if (active_writer.load(.acquire) or inverse != ~value) failed.store(true, .release);
        _ = reads.fetchAdd(1, .monotonic);
        _ = active_readers.fetchSub(1, .release);
        gate.unlockRead(owner.slot);
    }
}
fn writer(_: ?*anyopaque) void {
    while (!go.load(.acquire)) std.atomic.spinLoopHint();
    for (0..2000) |_| {
        gate.lockWrite();
        if (active_writer.swap(true, .acq_rel) or active_readers.load(.acquire) != 0) failed.store(true, .release);
        value += 1;
        inverse = ~value;
        active_writer.store(false, .release);
        gate.unlockWrite();
    }
}
fn oneWriter(_: ?*anyopaque) void {
    gate.lockWrite();
    value += 1;
    inverse = ~value;
    gate.unlockWrite();
}
fn oneReader(_: ?*anyopaque) void {
    gate.lockRead(1);
    if (inverse != ~value) failed.store(true, .release);
    yielded_reader.store(true, .release);
    gate.unlockRead(1);
}
var turn: threads.PausableMutex = .{};
var turns_refused: std.atomic.Value(u32) = .init(0);
var turns_taken: std.atomic.Value(u32) = .init(0);
var turn_count: u64 = 0;
fn oneTurn(_: ?*anyopaque) void {
    if (turn.lockUnlessPaused()) {
        _ = turns_taken.fetchAdd(1, .acq_rel);
        turn.unlock();
    } else _ = turns_refused.fetchAdd(1, .acq_rel);
}
fn manyTurns(_: ?*anyopaque) void {
    for (0..10000) |round| {
        if (round % 2 == 0) turn.lock() else if (!turn.lockUnlessPaused()) return;
        turn_count += 1;
        turn.unlock();
    }
}
/// Milliseconds of yields are enough here: any clock that goes on will do.
var ticks: std.atomic.Value(i64) = .init(0);
fn clock() i64 {
    return ticks.fetchAdd(100000, .monotonic);
}
fn waitNonzero(word: *const std.atomic.Value(u32)) bool {
    for (0..100000) |_| {
        if (word.load(.acquire) != 0) return true;
        threads.yieldProcessor();
    }
    return false;
}

pub fn main(init: std.process.Init) !void {
    var activity: threads.WorkerActivity(8) = .init(6);
    if (activity.count() != 0) return error.NonemptyActivity;
    for (0..6) |slot| {
        // No false sharing even on platforms with 128-byte coherency lines.
        if (@intFromPtr(&activity.slots[slot]) % 128 != 0 or @intFromPtr(&gate.slots[slot]) % 128 != 0) return error.SharedReaderCacheLine;
        activity.enter(slot);
        if (activity.count() != slot + 1) return error.ActivityPublication;
    }
    for (0..6) |slot| activity.leave(slot);
    if (activity.count() != 0 or @TypeOf(activity).countOpaque(&activity) != 0) return error.LeakedActivity;

    if (!gate.tryLockRead(0) or !gate.tryLockRead(1)) return error.IndependentReadersRejected;
    if (gate.tryLockWrite()) return error.WriterBypassedReaders;
    const epoch = gate.signal.epoch.load(.acquire);
    gate.unlockRead(0);
    gate.unlockRead(1);
    if (gate.signal.epoch.load(.acquire) != epoch) return error.UncontendedReaderNotification;
    if (!gate.tryLockWrite()) return error.WriterRejected;
    for (0..6) |slot| if (gate.tryLockRead(slot)) return error.ReaderBypassedWriter;
    gate.unlockWrite();
    if (!threads.available) {
        try std.Io.File.stdout().writeStreamingAll(init.io, "PASS reader-slot/activity sequential contracts; SKIP unsupported native workers\n");
        return;
    }

    // A queued writer closes admission before the last existing reader leaves.
    gate.lockRead(0);
    var queued: threads.Thread = .{};
    queued.start(&oneWriter, null) catch |err| { gate.unlockRead(0); return err; };
    const intent = waitNonzero(&gate.writers);
    const bypassed = gate.tryLockRead(1);
    if (bypassed) gate.unlockRead(1);
    gate.unlockRead(0);
    try queued.join();
    if (!intent or bypassed or value != 1 or inverse != ~value) return error.QueuedWriterAdmission;

    // The exclusive caller can hand a consistent version to queued readers,
    // then reacquire before changing it. It retains its external writer mutex
    // (there are no other writers in this phase).
    gate.lockWrite();
    var yielding: threads.Thread = .{};
    yielding.start(&oneReader, null) catch |err| { gate.unlockWrite(); return err; };
    const waiting = waitNonzero(&gate.readers_waiting);
    var handed_off = false;
    for (0..64) |_| {
        handed_off = gate.yieldWrite() or handed_off;
        if (yielded_reader.load(.acquire)) break;
    }
    const progressed = yielded_reader.load(.acquire);
    gate.unlockWrite();
    try yielding.join();
    if (!waiting or !handed_off or !progressed) return error.CooperativeReaderHandoff;

    // A writer that meets a long read gives up at its deadline and lets new
    // readers in; it learns when that read has left, not a later one.
    gate.lockRead(0);
    if (gate.lockWriteUntil(&clock, clock() + 2000000)) return error.WriterEnteredBesideReader;
    if (gate.writers.load(.acquire) != 0) return error.AbandonedWriterIntent;
    const long = gate.holders();
    if (long[0] == 0 or long[1] != 0) return error.LongReaderNotNamed;
    if (!gate.tryLockRead(1)) return error.ReaderHeldByAbandonedWriter;
    if (gate.awaitHolders(&long, 2)) return error.LongReaderReportedGone;
    gate.unlockRead(0);
    gate.lockRead(0);
    if (!gate.awaitHolders(&long, 0)) return error.LaterReaderTakenForLong;
    gate.unlockRead(0);
    gate.unlockRead(1);
    if (!gate.lockWriteUntil(&clock, clock())) return error.WriterRefusedFreeGate;
    gate.unlockWrite();

    // A long reader that says what it reads is passed by writers of other
    // parts only, and what it said ends with its stay.
    const first_part: Gate.Scope = 1;
    const second_part: Gate.Scope = 2;
    gate.lockRead(0);
    if (gate.passed(first_part) or gate.tryLockWriteFor(first_part)) return error.SilentReaderPassed;
    gate.declare(0, first_part);
    if (gate.passed(first_part) or !gate.passed(second_part) or gate.passed(first_part | second_part)) return error.DeclaredScope;
    if (gate.passed(Gate.everything) or gate.tryLockWrite()) return error.WriterOfAllPassedReader;
    // It cannot take anything back or add to it.
    gate.declare(0, second_part);
    if (gate.passed(first_part) or !gate.passed(second_part)) return error.DeclarationChanged;
    if (gate.holdersOf(first_part)[0] == 0 or gate.holdersOf(second_part)[0] != 0 or gate.holders()[0] == 0) return error.HoldersOfScope;
    const declared = gate.holders();
    if (gate.awaitHoldersOf(&declared, 2, first_part) or !gate.awaitHoldersOf(&declared, 0, second_part)) return error.AwaitedWrongScope;
    if (gate.lockWriteUntilFor(&clock, clock() + 2000000, first_part)) return error.WriterEnteredBesideItsReader;
    if (!gate.tryLockWriteFor(second_part)) return error.WriterOfOtherPartRefused;
    if (gate.tryLockRead(1)) return error.ReaderBypassedScopedWriter;
    // The writer finds it changes more: the gate stays shut meanwhile.
    if (gate.passed(first_part | second_part)) return error.WidenedPastReader;
    gate.unlockRead(0);
    gate.awaitPassed(first_part | second_part);
    gate.unlockWrite();
    // The next reader in the slot has said nothing.
    gate.lockRead(0);
    if (gate.passed(second_part)) return error.StaleDeclaration;
    gate.unlockRead(0);

    // A paused holder sends away the threads that wait for its mutex, those
    // asleep on it too, and only until it goes on.
    turn.lock();
    var refused: threads.Thread = .{};
    refused.start(&oneTurn, null) catch |err| { turn.unlock(); return err; };
    for (0..200) |_| threads.yieldProcessor();
    turn.pause();
    try refused.join();
    if (turns_refused.load(.acquire) != 1 or turns_taken.load(.acquire) != 0) return error.PausedMutexHeldWaiter;
    turn.proceed();
    var taken: threads.Thread = .{};
    taken.start(&oneTurn, null) catch |err| { turn.unlock(); return err; };
    for (0..200) |_| threads.yieldProcessor();
    turn.unlock();
    try taken.join();
    if (turns_refused.load(.acquire) != 1 or turns_taken.load(.acquire) != 1 or !turn.tryLock()) return error.PausableMutexOwnership;
    turn.unlock();
    var turners: [4]threads.Thread = @splat(.{});
    for (&turners) |*thread| try thread.start(&manyTurns, null);
    for (&turners) |*thread| try thread.join();
    if (turn_count != 40000) return error.PausableMutexExclusion;

    var owners: [6]Owner = undefined;
    var workers: [8]threads.Thread = @splat(.{});
    var started: usize = 0;
    defer {
        go.store(true, .release);
        for (workers[0..started]) |*worker| worker.join() catch @panic("live reader-slot worker");
    }
    for (&workers, 0..) |*worker, index| {
        if (index < owners.len) owners[index] = .{ .slot = index };
        try worker.start(if (index < owners.len) &reader else &writer, if (index < owners.len) &owners[index] else null);
        started += 1;
    }
    go.store(true, .release);
    for (&workers) |*worker| try worker.join();
    started = 0;
    if (failed.load(.acquire) or reads.load(.acquire) != 12000 or value != 4001 or inverse != ~value) return error.ReaderSlotPublication;
    if (gate.writers.load(.acquire) != 0 or gate.readers_waiting.load(.acquire) != 0 or !gate.tryLockWrite()) return error.LeakedSlotOwnership;
    gate.unlockWrite();
    try std.Io.File.stdout().writeStreamingAll(init.io, "PASS reader slots: 12000 checked reads, 4001 exclusive publications, writer intent, cooperative yield and activity; native workers=8\n");
}
