//! Writer maintenance of exact fact summaries (docs/SQL_FACT_SUMMARIES.md).
//!
//! Publication (and change-record replay) reports every committed row change
//! of a table through `Storage.fact_observer` before the table summary moves.
//! Each summary of that table that is current at the change's prior commit
//! sequence takes the change's delta in place and moves to the new sequence:
//! counts and sums (and their prefixes) add and subtract exactly, minimum and
//! maximum planes and presence bits grow exactly. A removal that a plane
//! cannot express (the removed value is a cell's extreme, or a presence bit
//! another row may share) drops that plane or entry instead, and the next
//! reader that needs it rebuilds it. A value a dictionary has no place for
//! (outside its span, NULL, or a fact value a held dictionary lacks) drops
//! the entry too. A key without a dimension row has no ordinal: the row is
//! not counted, exactly as the build leaves it out, and `dropped` counts it
//! (a roll-up to an axis of all keys trusts that count).
//!
//! Nothing waits. A writer takes an entry only with the builder's try-lock;
//! an entry it cannot take is left at its old commit sequence, which no
//! reader matches once the table summary has moved. Readers use an entry only
//! when their snapshot is at or past the table's summary sequence, the same
//! rule as the committed projection the entry summarises, so a snapshot older
//! than the last commit scans as before.
const math = @import("std").math;

pub fn Writer(comptime F: type, comptime S: type, comptime V: type, comptime identity: fn (*const S.Table) usize,
    comptime absent: u32, comptime none: u16) type {
    return struct {
        const Summary = F.Summary;
        const Dictionary = F.Dictionary;
        const Observer = *const fn (*const S.Table, S.FactChange) void;
        /// Prefix cells times planes one row change may rewrite; a wider
        /// prefix summary is dropped and rebuilt instead.
        const prefix_work = 1 << 16;
        /// Plane cells each entry rewrote for the commit `spent_csn`. A
        /// commit whose deltas cost an entry more than rebuilding it would
        /// (about rows x planes) drops the entry instead.
        var spent: [F.summary_count]usize = @splat(0);
        var spent_csn: [F.summary_count]u64 = @splat(0);
        const Stale = error{Stale};

        /// Called by every summary builder: a table with no summary needs
        /// no maintenance, so installation waits for the first build.
        pub fn install() void {
            if (@atomicLoad(usize, &S.fact_observer, .acquire) == 0) @atomicStore(usize, &S.fact_observer, @intFromPtr(@as(Observer, &observe)), .release);
        }

        fn observe(table: *const S.Table, change: S.FactChange) void {
            const fact = identity(table);
            const rows_after = change.prior_rows + @intFromBool(change.added != null) - @intFromBool(change.removed != null);
            for (F.summaries, F.summary_state, F.summary_ready, spent[0..F.summaries.len], spent_csn[0..F.summaries.len]) |*entry, *state, *ready, *work, *work_csn| {
                if (!@atomicLoad(bool, ready, .acquire) or entry.fact != fact) continue;
                // A busy entry stays at its old sequence: unreachable.
                if (!F.lock(state)) continue;
                const current = ready.* and entry.fact == fact and change.valid and entry.csn == change.prior_csn and entry.rows == change.prior_rows;
                if (work_csn.* != change.csn) {
                    work_csn.* = change.csn;
                    work.* = 0;
                }
                if (current and apply(table, entry, change, rows_after, work)) {
                    entry.csn = change.csn;
                    entry.rows = rows_after;
                } else ready.* = false;
                F.abandon(state);
            }
            // Dictionaries of the values the fact holds follow its sequence
            // while every added value already has an ordinal. A value that
            // no row holds any more keeps an ordinal with empty cells.
            for (F.dictionaries, F.dictionary_state, F.dictionary_ready) |*entry, *state, *ready| {
                if (!@atomicLoad(bool, ready, .acquire) or entry.fact != fact or entry.dimension != 0 or !entry.classes) continue;
                if (!F.lock(state)) continue;
                const current = ready.* and entry.fact == fact and entry.dimension == 0 and entry.classes and change.valid and
                    entry.dimension_csn == change.prior_csn;
                const holds = if (change.added) |cells| (if (ordinal(entry, cells)) |at| at != absent else |_| false) else true;
                if (current and holds) entry.dimension_csn = change.csn else ready.* = false;
                F.abandon(state);
            }
            // A dimension row rewritten with its key and class values left
            // alone maps every key exactly as before: the dictionaries over
            // that dimension follow its sequence, and the summaries using
            // them stay current. Any other change of a dimension row leaves
            // them at the old sequence, which no reader matches once the
            // dimension's summary has moved; the next reader rebuilds them.
            const old = change.removed orelse return;
            const new = change.added orelse return;
            const key = table.primary_column orelse return;
            if (!change.valid or !sameValue(&old[key], &new[key])) return;
            for (F.dictionaries, F.dictionary_state, F.dictionary_ready) |*entry, *state, *ready| {
                if (!@atomicLoad(bool, ready, .acquire) or entry.dimension != fact) continue;
                if (!F.lock(state)) continue;
                if (ready.* and entry.dimension == fact and entry.dimension_csn == change.prior_csn and sameClasses(table, entry, old, new))
                    entry.dimension_csn = change.csn;
                F.abandon(state);
            }
        }

        /// Whether a dimension row change keeps every class value of a
        /// dictionary (the roll-up group each class digit names).
        fn sameClasses(table: *const S.Table, entry: *const Dictionary, old: []const V.Cell, new: []const V.Cell) bool {
            if (!entry.classes) return true;
            for (entry.class_columns[0..entry.class_count]) |column| {
                if (column >= old.len or column >= new.len or column >= table.column_count) return false;
                // A roll-up tells its groups apart by V.compare: the same
                // group, so the same class digit.
                if (!table.rollups[column].valid or V.compare(&old[column], &new[column]) != 0) return false;
            }
            return true;
        }

        /// Pins dictionary `index` if it is still the build `generation`.
        fn pinned(index: usize, generation: u64) ?*Dictionary {
            if (!F.pin(&F.dictionary_state[index])) return null;
            if (F.dictionary_ready[index] and F.dictionaries[index].generation == generation) return &F.dictionaries[index];
            F.unpin(&F.dictionary_state[index]);
            return null;
        }

        fn integral(cell: *const V.Cell) ?i64 {
            return switch (cell.*) {
                .integer => |value| value,
                .date => |value| value,
                else => null,
            };
        }

        fn sameValue(a: *const V.Cell, b: *const V.Cell) bool {
            if (a.* == .null_value and b.* == .null_value) return true;
            const left = integral(a) orelse return false;
            const right = integral(b) orelse return false;
            return left == right;
        }

        /// The row's ordinal in `dictionary`; `absent` for a key without a
        /// dimension row (the build does not count it either).
        fn ordinal(dictionary: *Dictionary, cells: []const V.Cell) Stale!u32 {
            if (dictionary.column == none) return 0;
            const value = integral(&cells[dictionary.column]) orelse return error.Stale;
            const offset = @as(u64, @bitCast(value)) -% @as(u64, @bitCast(dictionary.low));
            if (offset >= dictionary.span) return error.Stale;
            const at = dictionary.ordinals()[@intCast(offset)];
            // Dictionaries of the fact's own values hold every value it had.
            if (at == absent and dictionary.dimension == 0) return error.Stale;
            return at;
        }

        fn apply(table: *const S.Table, entry: *Summary, change: S.FactChange, rows_after: i64, work: *usize) bool {
            var pins: [3]usize = undefined;
            var pin_count: usize = 0;
            defer for (pins[0..pin_count]) |index| F.unpin(&F.dictionary_state[index]);
            var keys: [3]?*Dictionary = .{ null, null, null };
            const wanted = [3]struct { index: usize, generation: u64 }{
                .{ .index = entry.dictionaries[0], .generation = entry.generations[0] },
                .{ .index = if (entry.presence and !pairedPresence(entry)) F.no_dictionary else entry.dictionaries[1], .generation = entry.generations[1] },
                .{ .index = entry.third, .generation = entry.third_generation },
            };
            for (wanted, &keys) |want, *key| {
                if (want.index == F.no_dictionary) continue;
                key.* = pinned(want.index, want.generation) orelse return false;
                pins[pin_count] = want.index;
                pin_count += 1;
            }
            if (change.removed) |old| if (change.added) |new| if (unchanged(entry, keys, old, new)) return true;
            if (entry.presence) return presence(entry, keys, change);
            const budget = @max(table.scan_high, prefix_work) * entry.planes;
            // Add first: a removal is then less often a cell's extreme.
            if (change.added) |cells| place(entry, keys, cells, true, work, budget) catch return false;
            if (change.removed) |cells| place(entry, keys, cells, false, work, budget) catch return false;
            if (change.added != null) for (0..table.column_count) |column| {
                if (entry.sum[column] != 0 and !sumsFit(table, column, rows_after)) return false;
            };
            return true;
        }

        /// Every column the entry reads holds the same value in both rows.
        fn unchanged(entry: *const Summary, keys: [3]?*Dictionary, old: []const V.Cell, new: []const V.Cell) bool {
            for (keys) |held| if (held) |key| {
                if (key.column != none and !sameValue(&old[key.column], &new[key.column])) return false;
            };
            if (entry.presence) return sameValue(&old[entry.presence_column], &new[entry.presence_column]);
            for (old, new, 0..) |*a, *b, column| {
                if (column >= entry.sum.len) break;
                if (entry.sum[column] == 0 and entry.min[column] == 0 and entry.max[column] == 0) continue;
                if (!sameValue(a, b)) return false;
            }
            return true;
        }

        /// Adds (or removes) one row at its cell of every plane.
        fn place(entry: *Summary, keys: [3]?*Dictionary, cells: []const V.Cell, add: bool, work: *usize, budget: usize) Stale!void {
            const a = try ordinal(keys[0].?, cells);
            const b = try ordinal(keys[1].?, cells);
            const code = if (keys[2]) |third| try ordinal(third, cells) else 0;
            if (a == absent or b == absent or code == absent) {
                // No cell counts the row: the build's `dropped` does.
                entry.dropped += if (add) 1 else -1;
                return;
            }
            const width = entry.counts[1];
            if (a >= entry.counts[0] or b >= width or code >= entry.depth) return error.Stale;
            const cell = (@as(usize, a) * width + b) * entry.depth + code;
            // A prefix summary accumulates along the second ordinal: the
            // row reaches its own cell and every later one of its row.
            const end = if (entry.prefix) @as(usize, a) * width + width else cell + 1;
            const counts = entry.plane(0);
            if (!add) {
                const own = counts[cell] - (if (entry.prefix and b != 0) counts[cell - 1] else 0);
                if (own <= 0) return error.Stale;
            }
            var planes: usize = 1;
            for (entry.sum[0..cells.len]) |held| planes += @intFromBool(held != 0);
            if ((end - cell) * planes > prefix_work) return error.Stale;
            work.* += (end - cell) * planes;
            if (work.* > budget) return error.Stale;
            const sign: i64 = if (add) 1 else -1;
            for (counts[cell..end]) |*count| count.* += sign;
            for (cells, 0..) |*value_cell, column| {
                if (column >= entry.sum.len) break;
                if (entry.sum[column] == 0 and entry.min[column] == 0 and entry.max[column] == 0) continue;
                const value = integral(value_cell) orelse return error.Stale;
                if (entry.sum[column] != 0) {
                    const delta = if (add) value else math.negate(value) catch return error.Stale;
                    for (entry.plane(entry.sum[column])[cell..end]) |*total| {
                        const sum = @addWithOverflow(total.*, delta);
                        if (sum[1] != 0) return error.Stale;
                        total.* = sum[0];
                    }
                }
                if (entry.min[column] != 0) {
                    const out = &entry.plane(entry.min[column])[cell];
                    if (add) out.* = @min(out.*, value) else if (value <= out.*) entry.min[column] = 0;
                }
                if (entry.max[column] != 0) {
                    const out = &entry.plane(entry.max[column])[cell];
                    if (add) out.* = @max(out.*, value) else if (value >= out.*) entry.max[column] = 0;
                }
            }
        }

        /// Presence rows keyed by a second dictionary too (one row per
        /// cell of both); otherwise one row per first ordinal.
        fn pairedPresence(entry: *const Summary) bool {
            return entry.dictionaries[1] != entry.dictionaries[0] or entry.counts[1] != 1;
        }

        /// The presence row of `cells`, or `absent` when no row holds it.
        fn presenceRow(entry: *const Summary, keys: [3]?*Dictionary, cells: []const V.Cell) Stale!u32 {
            const a = try ordinal(keys[0].?, cells);
            if (a == absent) return absent;
            if (a >= entry.counts[0]) return error.Stale;
            const second = keys[1] orelse return a;
            const b = try ordinal(second, cells);
            if (b == absent) return absent;
            if (b >= entry.counts[1]) return error.Stale;
            return @intCast(@as(usize, a) * entry.counts[1] + b);
        }

        /// Presence bits only grow: a removal another row may share drops
        /// the entry.
        fn presence(entry: *Summary, keys: [3]?*Dictionary, change: S.FactChange) bool {
            if (change.removed) |cells| {
                const at = presenceRow(entry, keys, cells) catch return false;
                if (at != absent) return false;
            }
            const cells = change.added orelse return true;
            const at = presenceRow(entry, keys, cells) catch return false;
            if (at == absent) return true;
            const value = integral(&cells[entry.presence_column]) orelse return false;
            const relative = @as(u64, @bitCast(value)) -% @as(u64, @bitCast(entry.presence_base));
            if (relative >= entry.presence_span) return false;
            entry.bits(at)[@intCast(relative / 64)] |= @as(u64, 1) << @as(u6, @truncate(relative));
            return true;
        }

        /// The build's condition for a sum plane (sumPrefixesFitI64) at the
        /// row count after the change: every subset sum fits i64.
        fn sumsFit(table: *const S.Table, column: usize, rows: i64) bool {
            const bounds = table.integer_bounds[column];
            if (!bounds.known) return false;
            const count: i128 = rows;
            return count * @as(i128, @min(bounds.low, 0)) >= math.minInt(i64) and
                count * @as(i128, @max(bounds.high, 0)) <= math.maxInt(i64);
        }
    };
}
