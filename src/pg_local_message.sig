//! Ordered same-host PostgreSQL point reads over a canonical mapped arena.
const bpf = @import("platform/bpf_socket_context.sig");
const wire = @import("db/pg_local_key.sig");
const Layout = @import("core/sql/packed_key_layout.sig").MappedLayout;
const Slot = wire.CanonicalProjection(Layout);

const page_bytes = 4096;
const Page = [page_bytes]u8;
const Match = wire.KernelRead;

inline fn page(offset: u64) ?*Page {
    const index = offset >> 12;
    if (index > 0xffffffff) return null;
    return bpf.lookup(Page, .arena, @intCast(index));
}

inline fn read(comptime T: type, offset: u64) ?T {
    const memory = page(offset) orelse return null;
    const within = offset & (page_bytes - 1);
    if (within > page_bytes - @sizeOf(T)) return null;
    const bytes: *align(1) const volatile T = @ptrCast(&memory[within]);
    return bytes.*;
}

inline fn redirect(ctx: *bpf.Message, cookie: *const u64) i32 {
    return bpf.helper(fn (*bpf.Message, usize, *const u64, u64) callconv(.c) i32, 71)(
        ctx, bpf.resource(.sockets), cookie, 1,
    );
}

inline fn put(comptime T: type, out: *[wire.reply_max]u8, offset: usize, number: T) void {
    const width = comptime @typeName(T);
    asm volatile ("*(" ++ width ++ " *)(%[target] + 0) = %[value]"
        :
        : [target] "r" (&out[offset]), [value] "r" (@as(u64, @byteSwap(number))),
    );
}

inline fn unaligned(comptime T: type, address: *const volatile u8) T {
    const width = comptime @typeName(T);
    const loaded = asm volatile ("%[value] = *(" ++ width ++ " *)(%[source] + 0)"
        : [value] "=r" (-> u64),
        : [source] "r" (address),
    );
    return @truncate(loaded);
}

inline fn packetPointer(address: usize, end: usize, comptime width: usize) ?*volatile u8 {
    // Keep the one-past pointer for the verifier. LLVM otherwise reduces
    // the comparison to address < end, which Linux cannot use as a bound.
    const immediate = comptime switch (width) {
        1 => "1",
        4 => "4",
        8 => "8",
        else => unreachable,
    };
    const next = asm volatile ("%[next] = %[address]\n%[next] += " ++ immediate
        : [next] "=r" (-> usize),
        : [address] "r" (address),
    );
    return if (next <= end) @ptrFromInt(address) else null;
}

inline fn checkedIndex(value: usize, comptime mask: usize) usize {
    // Retain the bound on the pointer's actual offset after LLVM combines
    // the surrounding arithmetic.
    const immediate = comptime @import("std").fmt.comptimePrint("{d}", .{mask});
    return asm volatile ("%[output] = %[index]\n%[output] &= " ++ immediate
        : [output] "=r" (-> usize),
        : [index] "r" (value),
    );
}

inline fn field(row: *Page, base: usize, column: *const volatile wire.Column, matched: *Match, cursor: usize) ?usize {
    const out = &matched.reply;
    const bitmap = base + @as(usize, column.bitmap_byte);
    const offset = base + @as(usize, column.offset);
    if (cursor > wire.reply_max - 4) return null;
    const position = checkedIndex(cursor, wire.reply_max - 1);
    if (position > wire.reply_max - 4 or bitmap >= page_bytes or offset > page_bytes - 8) return null;
    const mask = column.bitmap_mask;
    if (@as(*const volatile u8, &row[bitmap]).* & mask == 0) {
        put(u32, out, position, 0xffffffff);
        return position + 4;
    }
    const width = column.width;
    if (width != 0) {
        if (position > wire.reply_max - 12) return null;
        put(u32, out, position, width);
        const payload = position + 4;
        switch (width) {
            2 => put(u16, out, payload, unaligned(u16, &row[offset])),
            4 => put(u32, out, payload, unaligned(u32, &row[offset])),
            8 => put(u64, out, payload, unaligned(u64, &row[offset])),
            else => return null,
        }
        return payload + width;
    }
    const prefix = column.text_prefix;
    const length: u64 = switch (prefix) {
        1 => @as(*const volatile u8, &row[offset]).*,
        8 => unaligned(u64, &row[offset]),
        else => return null,
    };
    if (length > column.text_capacity or length > wire.reply_max - 4) return null;
    const payload = position + 4;
    const source = offset + prefix;
    if (length > wire.reply_max - payload or length > page_bytes - source) return null;
    put(u32, out, position, @intCast(length));
    if (length != 0) {
        const count = matched.text_count;
        if (count >= wire.columns_max) return null;
        matched.text[checkedIndex(count, wire.columns_max - 1)] = .{
            .from = @intCast(source), .to = @intCast(payload), .length = @intCast(length),
        };
        matched.text_count = count + 1;
    }
    return payload + length;
}

inline fn copyText(matched: *Match) bool {
    const next = matched.next_text;
    if (next >= matched.text_count or next >= wire.columns_max) return false;
    const span = matched.text[checkedIndex(next, wire.columns_max - 1)];
    const row = page(matched.row) orelse return false;
    var index: usize = 0;
    const length = span.length;
    if (length == 0 or length > wire.reply_max) return false;
    while (index + 8 <= length and index <= wire.reply_max - 8) : (index += 8) {
        const from = @as(usize, span.from) + index;
        const to = @as(usize, span.to) + index;
        if (from > page_bytes - 8 or to > wire.reply_max - 8) return false;
        const source_offset = checkedIndex(from, page_bytes - 1);
        const destination_offset = checkedIndex(to, wire.reply_max - 1);
        if (source_offset > page_bytes - 8 or destination_offset > wire.reply_max - 8) return false;
        const source = &row[source_offset];
        const destination = &matched.reply[destination_offset];
        _ = asm volatile ("%[value] = *(u64 *)(%[source] + 0)\n*(u64 *)(%[destination] + 0) = %[value]"
            : [value] "=&r" (-> u64),
            : [source] "r" (source), [destination] "r" (destination),
        );
    }
    while (index < length and index < wire.reply_max) : (index += 1) {
        const from = @as(usize, span.from) + index;
        const to = @as(usize, span.to) + index;
        if (from >= page_bytes or to >= wire.reply_max) return false;
        const source: *const volatile u8 = &row[checkedIndex(from, page_bytes - 1)];
        matched.reply[checkedIndex(to, wire.reply_max - 1)] = source.*;
    }
    matched.next_text = next + 1;
    return true;
}

inline fn planSlot(flow: *bpf.Flow) ?*const volatile Slot {
    const offset = bpf.load(&flow.plan_offset);
    if (offset < page_bytes or offset & (Slot.slot_bytes - 1) != 0) return null;
    const slot_page = page(offset) orelse return null;
    const within = offset & (page_bytes - Slot.slot_bytes);
    return @alignCast(@ptrCast(&slot_page[within]));
}

inline fn equalMask(lhs: usize, rhs: usize) u64 {
    // Bounded byte positions have no sign bit. This emits all ones only
    // for equality and keeps the packet word loop free of mask branches.
    return asm volatile ("%[mask] = %[lhs]\n%[mask] ^= %[rhs]\n%[mask] += -1\n%[mask] s>>= 63"
        : [mask] "=&r" (-> u64),
        : [lhs] "r" (lhs), [rhs] "r" (rhs),
    );
}

inline fn match(ctx: *bpf.Message, signature: *const volatile wire.Request) ?u32 {
    const size = ctx.size;
    if (size > wire.Request.max_bytes or size != signature.len or size < 4) return null;
    const key_at = signature.key_offset;
    if (signature.key_bytes != 4 or @as(usize, key_at) + 4 > size) return null;
    const data = ctx.data;
    const end = ctx.data_end;
    const key = packetPointer(data + key_at, end, 4) orelse return null;
    const value = @byteSwap(unaligned(u32, key));
    const key_word = @as(usize, key_at) & ~@as(usize, 7);
    const shift: u6 = @truncate(@as(u64, key_at) << 3);
    const low = @as(u64, 0xffffffff) << shift;
    const high = if (shift <= 32) 0 else @as(u64, 0xffffffff) >> @as(u6, @intCast(64 - @as(u7, shift)));
    var difference: u64 = 0;
    var index: usize = 0;
    while (index + 8 <= size and index <= wire.Request.max_bytes - 8) : (index += 8) {
        const frame = packetPointer(data + index, end, 8) orelse return null;
        const expected = unaligned(u64, &signature.bytes[index]);
        const parameter = (low & equalMask(index, key_word)) | (high & equalMask(index, key_word + 8));
        difference |= (unaligned(u64, frame) & ~parameter) ^ expected;
    }
    while (index < size and index < wire.Request.max_bytes) : (index += 1) {
        const byte = (packetPointer(data + index, end, 1) orelse return null).*;
        if (index < key_at or index >= @as(usize, key_at) + 4) difference |= byte ^ signature.bytes[index];
    }
    return if (difference == 0) value else null;
}

inline fn encode(ctx: *bpf.Message, flow: *bpf.Flow, who: bpf.Identity, ticket: u64, matched: *Match) ?usize {
    if (matched.cookie != who.own or matched.ticket != ticket) return null;
    const out = &matched.reply;
    const value = matched.key;
    const slot = planSlot(flow) orelse return null;
    const sequence = slot.sequence;
    if (sequence == 0 or sequence & 1 != 0 or sequence != matched.sequence) return null;
    const plan = &slot.plan;
    const epoch_page = page(0) orelse return null;
    const epoch_word: *align(1) const volatile u64 = @ptrCast(epoch_page);
    const epoch = epoch_word.*;
    if (epoch == 0 or epoch & 1 != 0 or epoch != plan.arena_epoch) return null;
    if (plan.backend_cookie != who.peer or plan.consumed != ticket >> 1 or plan.peer_port != ctx.ends.local_port) return null;

    const layout = &plan.layout;
    const row_index: u64 = @bitCast(@as(i64, @as(i32, @bitCast(value))) -% layout.key_base);
    if (row_index >= layout.row_count) return null;
    const link = read(u32, layout.row_directory + row_index * layout.row_slot_bytes + layout.newest_offset) orelse return null;
    if (link == 0 or link > layout.version_capacity) return null;
    const version = layout.version_headers + @as(u64, link - 1) * layout.version_bytes;
    const row_link = read(u32, version + layout.version_row_link_offset) orelse return null;
    if (row_link != row_index + 1) return null;
    const created = read(u64, version + layout.creation_csn_offset) orelse return null;
    if (created == 0 or created > plan.snapshot) return null;
    if ((read(u32, version + layout.deletion_epoch_offset) orelse return null) != 0) return null;
    const row_offset = layout.row_values + @as(u64, link - 1) * layout.row_stride;
    const row = page(row_offset) orelse return null;
    const base = row_offset & (page_bytes - 1);
    const key_bitmap = base + @as(usize, plan.key.bitmap_byte);
    const key_offset = base + @as(usize, plan.key.offset);
    if (key_bitmap >= page_bytes or key_offset > page_bytes - 4 or
        @as(*const volatile u8, &row[key_bitmap]).* & plan.key.bitmap_mask == 0)
        return null;
    const actual: *align(1) const volatile u32 = @ptrCast(&row[key_offset]);
    if (actual.* != value) return null;

    const count = plan.column_count;
    const columns = ((count -% 1) & (wire.columns_max - 1)) + 1;
    if (count != columns) return null;
    inline for (wire.bind_complete, 0..) |byte, i| out[i] = byte;
    out[5] = 'D';
    put(u16, out, 10, @intCast(columns));
    var length: usize = 12;
    var column: usize = 0;
    while (column < columns and column < wire.columns_max) : (column += 1) {
        const index_in_slot = checkedIndex(column, wire.columns_max - 1);
        if (column != index_in_slot) return null;
        length = field(row, base, &plan.columns[index_in_slot], matched, length) orelse return null;
    }
    if (length < 12 or length > wire.reply_max - wire.select_ready.len) return null;
    const row_end = checkedIndex(length, wire.reply_max - 1);
    if (row_end < 12 or row_end > wire.reply_max - wire.select_ready.len) return null;
    put(u32, out, 6, @intCast(row_end - 6));
    inline for (wire.select_ready, 0..) |byte, i| out[row_end + i] = byte;
    if (slot.sequence != sequence or epoch_word.* != epoch or bpf.load(&flow.cursor.word) != ticket or
        bpf.load(&flow.backend) != who.peer or bpf.load(&flow.client) != who.own)
        return null;
    matched.row = row_offset;
    matched.epoch = epoch;
    return row_end + wire.select_ready.len;
}

inline fn forward(flow: *bpf.Flow, size: u32) void {
    const bytes = @as(u64, size) << 1;
    var previous = bpf.load(&flow.cursor.word);
    var tries: u32 = 0;
    while (tries < 3) : (tries += 1) {
        const cursor = previous & ~@as(u64, 1);
        const next = if (bytes > 0xfffffffffffffffe - cursor) 0xfffffffffffffffe else cursor + bytes;
        previous = @cmpxchgStrong(u64, &flow.cursor.word, previous, next, .seq_cst, .seq_cst) orelse return;
    }
    _ = @atomicRmw(u64, &flow.cursor.word, .Xchg, 0xfffffffffffffffe, .seq_cst);
}

const Stage = enum(u32) { encode, copy, send, match };

inline fn nextStage(ctx: *bpf.Message, stage: Stage) void {
    _ = bpf.helper(fn (*bpf.Message, usize, u32) callconv(.c) i64, 12)(ctx, bpf.resource(.stage), @intFromEnum(stage));
}

inline fn run(ctx: *bpf.Message, comptime stage: Stage) i32 {
    @setEvalBranchQuota(10000);
    const is_backend = ctx.ends.local_port == bpf.resource(.service);
    const port = if (is_backend) @byteSwap(ctx.ends.remote_port) else ctx.ends.local_port;
    const sock = ctx.sk orelse return bpf.pass;
    const identity = bpf.identity(sock, null, 0) orelse return bpf.pass;
    const flow = bpf.lookup(bpf.Flow, .flows, port) orelse return bpf.pass;
    const own = identity.own;
    if (is_backend) {
        if (stage != .match) return bpf.drop;
        const peer = identity.peer;
        if (bpf.load(&flow.backend) != own or bpf.load(&flow.client) != peer)
            return bpf.pass;
        // A paired sender keeps all replies in the same ingress FIFO. A
        // closed destination must never switch a live socket to another queue.
        if (redirect(ctx, &peer) != bpf.pass) {
            bpf.store(&flow.backend, 0);
            return bpf.drop;
        }
        bpf.store(&flow.ordered_backend, own);
        return bpf.pass;
    }
    if (bpf.load(&flow.client) != own) return bpf.pass;
    const size = ctx.size;
    const ticket = bpf.load(&flow.cursor.word);
    if ((ticket & 1) == 0 or bpf.load(&flow.approved_client) != own) {
        forward(flow, size);
        return bpf.pass;
    }
    const peer = bpf.load(&flow.approved_backend);
    if (peer == 0 or peer != bpf.load(&flow.backend)) {
        forward(flow, size);
        return bpf.pass;
    }

    if (stage == .match) {
        offer(ctx, flow, own, ticket);
        // An unmatched request or an unavailable execution stage leaves
        // the complete original message on the normal socket.
        forward(flow, size);
        return bpf.pass;
    }
    const matched = bpf.lookup(Match, .scratch, 0) orelse {
        forward(flow, size);
        return bpf.pass;
    };
    if (stage == .encode) {
        if (encode(ctx, flow, .{ .own = own, .peer = peer }, ticket, matched)) |length| {
            matched.length = @intCast(length);
            nextStage(ctx, if (matched.text_count == 0) .send else .copy);
        }
        forward(flow, size);
        return bpf.pass;
    }
    if (matched.cookie != own or matched.ticket != ticket) {
        forward(flow, size);
        return bpf.pass;
    }
    if (stage == .copy) {
        if (copyText(matched)) {
            if (matched.next_text < matched.text_count) {
                nextStage(ctx, .copy);
            } else {
                const epoch_page = page(0);
                if (epoch_page) |base| {
                    const epoch: *align(1) const volatile u64 = @ptrCast(base);
                    if (epoch.* == matched.epoch) nextStage(ctx, .send);
                }
            }
        }
        forward(flow, size);
        return bpf.pass;
    }
    return send(ctx, flow, own, size, matched);
}

inline fn send(ctx: *bpf.Message, flow: *bpf.Flow, own: u64, size: u32, matched: *const Match) i32 {
    const length = matched.length;
    if (length == 0 or length > wire.reply_max) return bpf.drop;
    if (length != size) {
        const Resize = fn (*bpf.Message, u32, u32, u64) callconv(.c) i32;
        const resized = if (length > size)
            bpf.helper(Resize, 90)(ctx, 0, @intCast(length - size), 0)
        else
            bpf.helper(Resize, 91)(ctx, 0, @intCast(size - length), 0);
        if (resized != 0) {
            forward(flow, size);
            return bpf.pass;
        }
    }
    // A mutated request must never enter the backend's SQL stream.
    if (bpf.helper(fn (*bpf.Message, u32, u32, u64) callconv(.c) i32, 63)(ctx, 0, @intCast(length), 0) != 0)
        return bpf.drop;
    const data = ctx.data;
    const end = ctx.data_end;
    var i: usize = 0;
    while (i + 8 <= length and i <= wire.reply_max - 8) : (i += 8) {
        const destination = packetPointer(data + i, end, 8) orelse return bpf.drop;
        const value: *align(1) const u64 = @ptrCast(&matched.reply[i]);
        asm volatile ("*(u64 *)(%[destination] + 0) = %[value]"
            :
            : [destination] "r" (destination), [value] "r" (value.*),
        );
    }
    while (i < length and i < wire.reply_max) : (i += 1) {
        const destination = packetPointer(data + i, end, 1) orelse return bpf.drop;
        destination.* = matched.reply[i];
    }
    if (redirect(ctx, &own) != bpf.pass) return bpf.drop;
    _ = @atomicRmw(u64, &flow.direct, .Add, 1, .monotonic);
    return bpf.pass;
}

inline fn offer(ctx: *bpf.Message, flow: *bpf.Flow, own: u64, ticket: u64) void {
    const slot = planSlot(flow) orelse return;
    const sequence = slot.sequence;
    if (sequence == 0 or sequence & 1 != 0) return;
    const key = match(ctx, &slot.plan.request) orelse return;
    const matched = bpf.lookup(Match, .scratch, 0) orelse return;
    matched.cookie = own;
    matched.ticket = ticket;
    matched.sequence = sequence;
    matched.key = key;
    matched.text_count = 0;
    matched.next_text = 0;
    nextStage(ctx, .encode);
}

export fn verdict(ctx: *bpf.Message) i32 {
    return run(ctx, .match);
}

export fn execute(ctx: *bpf.Message) linksection(".text.execute") i32 {
    return run(ctx, .encode);
}

export fn copyTextStage(ctx: *bpf.Message) linksection(".text.copy") i32 {
    return run(ctx, .copy);
}

export fn transmit(ctx: *bpf.Message) linksection(".text.transmit") i32 {
    return run(ctx, .send);
}
