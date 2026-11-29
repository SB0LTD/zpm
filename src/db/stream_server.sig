//! Allocator-free protocol sessions over a caller-supplied byte stream.
//! The application owns the database, session, buffers and transport. A transport
//! provides read([]u8)!usize (zero is EOF) and writeAll([]const u8)!void.
//! This is suitable for delegated channels, UART and already accepted sockets;
//! it does not promise network listening, authentication or durable storage.
pub fn Server(comptime Database: type, comptime Protocol: type, comptime input_capacity: usize) type {
    if (input_capacity == 0) @compileError("stream input capacity must be nonzero");
    return struct {
        const Self = @This();
        input: [input_capacity]u8 = undefined,
        output: [Protocol.responseCapacity()]u8 = undefined,
        used: usize = 0,

        /// Serve one connection. All returned errors close that connection;
        /// applications must call their database disconnect/rollback policy.
        pub fn run(self: *Self, io: anytype, database: *Database, session: *Protocol) !void {
            self.used = 0;
            while (true) {
                const queued = if (comptime @hasDecl(Protocol, "queuedSimpleQuery")) session.queuedSimpleQuery() else false;
                if (self.used != 0 or queued) {
                    const reply = try session.handle(database, self.input[0..self.used], &self.output);
                    if (reply.consumed > self.used or reply.written > self.output.len) return error.InvalidProtocolReply;
                    // One stream is one session: nothing else could release a
                    // lock it waits for, so a parked statement ends the session.
                    if (@hasField(@TypeOf(reply), "blocked") and reply.blocked) return error.StatementBlocked;
                    const partial = reply.consumed == 0 and reply.written != 0;
                    if (partial and !queued) {
                        if (comptime @hasDecl(Protocol, "continuingResponse")) {
                            if (!session.continuingResponse()) return error.InvalidProtocolReply;
                        } else if (comptime @hasDecl(Protocol, "continuingSimpleQuery")) {
                            if (!session.continuingSimpleQuery()) return error.InvalidProtocolReply;
                        } else return error.InvalidProtocolReply;
                    }
                    if (reply.written != 0) try io.writeAll(self.output[0..reply.written]);
                    if (reply.close) return;
                    if (reply.consumed != 0) {
                        const remaining = self.used - reply.consumed;
                        // Explicit forward copy supports overlapping slices.
                        for (0..remaining) |i| self.input[i] = self.input[reply.consumed + i];
                        self.used = remaining;
                        continue;
                    }
                    // A simple Query batch keeps its original frame until
                    // the last step. Drain each reply before running the next.
                    if (partial) continue;
                    if (queued) return error.InvalidProtocolReply;
                }
                if (self.used == self.input.len) return error.RequestTooLarge;
                const count = try io.read(self.input[self.used..]);
                if (count > self.input.len - self.used) return error.InvalidReadCount;
                if (count == 0) {
                    if (self.used != 0) return error.UnexpectedEndOfStream;
                    return;
                }
                self.used += count;
            }
        }
    };
}
