//! The digital microphones behind Intel's audio DSP (cAVS 2.5: Tiger Lake).
//!
//! On these laptops the microphones are not on the HD Audio codec: their PDM
//! wires end at the DSP, and nothing is heard until the DSP runs firmware.
//! This file loads Intel's signed Sound Open Firmware (sof-tgl.ri, IPC
//! version 3), builds the smallest pipeline there is (microphones -> one
//! buffer -> host DMA) with messages of its own, no topology file, and hands
//! out 48 kHz 16-bit stereo.
//!
//! The DSP shares its PCI function with the HD Audio controller that plays
//! the speakers. What keeps them apart:
//!  - the controller is never reset here, and the codec, CORB, RIRB, GCTL
//!    and INTCTL are never touched;
//!  - only streams the playback driver does not use are taken (the second
//!    output for loading, the third input for capture), and only those are
//!    decoupled from the link (PPCTL.PROCEN), so playback stays coupled;
//!  - on any failure the DSP goes back into reset, without power, and every
//!    shared register gets back the value it had.
//!
//! Polled: `step` does a small piece of work and returns, never waiting for
//! more than a stream's reset (microseconds). No interrupts are enabled.
//!
//! Written from the SOF firmware's headers (BSD-3-Clause, v2.2) and, for
//! the registers and the boot order, the facts in Linux's SOF driver.
const std = @import("std");

fn get16(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .little);
}
fn get32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

// ── The firmware file ───────────────────────────────────────────────────────

/// Where the firmware file goes (sof-bin's intel-signed one: the DSP's ROM
/// starts nothing else on a laptop).
pub const firmware_path = "lib/firmware/intel/sof/sof-tgl.ri";
pub const ipc_major = 3;

pub const Firmware = struct {
    /// What the ROM is given: the signed image, without the extended
    /// manifest in front (that part is for the host).
    payload: []const u8 = &.{},
    abi: u32 = 0,
    /// Mailboxes, as offsets in the DSP's registers (BAR 4).
    from_dsp: u32 = 0,
    from_dsp_len: u32 = 0,
    to_dsp: u32 = 0,
    to_dsp_len: u32 = 0,

    pub const Error = error{ NotFirmware, Damaged, WrongAbi, TooBig };

    pub fn parse(file: []const u8) Error!Firmware {
        if (file.len < 16 or !std.mem.eql(u8, file[0..4], "XMan")) return error.NotFirmware;
        const full = get32(file, 4);
        var at: usize = get32(file, 8);
        if (get32(file, 12) >> 24 != 1) return error.WrongAbi;
        if (full % 4 != 0 or at < 16 or at > full or full + 4 > file.len) return error.Damaged;
        var f: Firmware = .{ .payload = file[full..] };
        while (at < full) {
            if (full - at < 8) return error.Damaged;
            const kind = get32(file, at);
            const size = get32(file, at + 4);
            if (size < 8 or size % 4 != 0 or size > full - at) return error.Damaged;
            const e = file[at..][0..size];
            switch (kind) {
                0 => { // sof_ipc_fw_version; its abi_version
                    if (size < 8 + 44) return error.Damaged;
                    f.abi = get32(e, 8 + 40);
                },
                1 => try f.windows(e),
                else => {},
            }
            at += size;
        }
        if (f.abi >> 24 != ipc_major) return error.WrongAbi;
        if (f.from_dsp_len < message_max or f.to_dsp_len < message_max) return error.Damaged;
        if (!std.mem.eql(u8, f.payload[0..4], "$CPD")) return error.Damaged;
        if (f.payload.len > Memory.firmware_pages * 4096) return error.TooBig;
        return f;
    }

    fn windows(f: *Firmware, e: []const u8) Error!void {
        if (e.len < 24) return error.Damaged;
        const n = get32(e, 20);
        if (n > 16 or e.len < 24 + n * 24) return error.Damaged;
        for (0..n) |i| {
            const w = e[24 + i * 24 ..][0..24];
            const id = get32(w, 8);
            const len = get32(w, 16);
            const off = get32(w, 20);
            if (id > 3 or len > window_step or off > window_step - len) return error.Damaged;
            const at = window_base + id * window_step + off;
            switch (get32(w, 4)) {
                0 => { // DOWNBOX: the host's messages, and their answers
                    f.to_dsp = at;
                    f.to_dsp_len = len;
                },
                1 => { // UPBOX: the DSP's own messages
                    f.from_dsp = at;
                    f.from_dsp_len = len;
                },
                else => {},
            }
        }
    }
};

const window_base = 0x80000;
const window_step = 0x20000;

// ── ACPI's NHLT: which microphones the board has ────────────────────────────

pub const Microphones = struct {
    count: u8,
    /// PDM controllers in use, one bit each, or 0 when the table's settings
    /// for the DSP do not say.
    pdm_mask: u32 = 0,
};

/// The digital microphones the table lists; null for none. The firmware
/// used here computes the PDM settings itself, so of the vendor's settings
/// only which controllers they turn on is of use.
pub fn nhltMicrophones(table: []const u8) ?Microphones {
    if (table.len < 37 or !std.mem.eql(u8, table[0..4], "NHLT")) return null;
    const end = @min(table.len, get32(table, 4));
    if (end < 37) return null;
    var at: usize = 37;
    var found: ?Microphones = null;
    for (0..table[36]) |_| {
        if (end - at < 23) break;
        const len = get32(table, at);
        if (len < 23 or len > end - at) break;
        const e = table[at..][0..len];
        at += len;
        if (e[4] != 2) continue; // (link type: DMIC)
        const caps_len = get32(e, 19);
        if (caps_len > e.len - 23) continue;
        const caps = e[23..][0..caps_len];
        var mics: Microphones = .{ .count = 0 };
        if (caps.len >= 3 and caps[1] == 1) mics.count = switch (caps[2]) {
            0xa, 0xb => 2,
            0xc, 0xd, 0xe => 4,
            0xf => if (caps.len >= 4) caps[3] else 0,
            else => 0,
        };
        formats(e[23 + caps_len ..], &mics);
        if (mics.count == 0) mics.count = 2;
        if (found == null or mics.count > found.?.count) found = mics;
    }
    return found;
}

fn formats(list: []const u8, mics: *Microphones) void {
    if (list.len < 1) return;
    const fixed = mics.count != 0;
    var at: usize = 1;
    for (0..list[0]) |_| {
        // WAVEFORMATEXTENSIBLE (40 bytes), then the DSP's settings.
        if (list.len - at < 44) return;
        const channels = get16(list, at + 2);
        const size = get32(list, at + 40);
        at += 44;
        if (size > list.len - at) return;
        const blob = list[at..][0..size];
        at += size;
        if (!fixed and channels <= 8) mics.count = @max(mics.count, @as(u8, @intCast(channels)));
        if (mics.pdm_mask == 0) mics.pdm_mask = pdmMask(blob);
    }
}

/// Gateway attributes, time slots, clock delay, the mask of FIFOs, one
/// OUTCONTROL word for each, then the mask of PDM controllers.
fn pdmMask(blob: []const u8) u32 {
    if (blob.len < 28) return 0;
    const fifos = get32(blob, 24);
    if (fifos == 0 or fifos > 3) return 0;
    const at = 28 + 4 * @as(usize, @popCount(fifos));
    if (blob.len < at + 4) return 0;
    const mask = get32(blob, at);
    return if (mask <= 3) mask else 0;
}

// ── Messages (SOF IPC version 3) ────────────────────────────────────────────

pub const message_max = 384;
const rate = 48000;
const channels_n = 2;
const frame_bytes = 8; // two 32-bit samples

/// Commands: a group in the top four bits, the command below it.
pub const Command = struct {
    pub const comp_new = 0x3001_0000;
    pub const comp_connect = 0x3003_0000;
    pub const pipe_new = 0x3010_0000;
    pub const pipe_complete = 0x3013_0000;
    pub const buffer_new = 0x3020_0000;
    pub const pcm_params = 0x6001_0000;
    pub const trigger_start = 0x6004_0000;
    pub const fw_ready = 0x7000_0000;
    pub const dai_config = 0x8001_0000;
};

/// The pipeline's parts, by the numbers this driver gives them.
const Id = struct {
    const microphones = 1;
    const buffer = 2;
    const host = 3;
    const scheduler = 4;
    const pipeline = 1;
};
const frame_s32 = 2;
const capture_direction = 1;
const dai_dmic = 2;

const Component = extern struct {
    size: u32,
    cmd: u32,
    id: u32,
    kind: u32,
    pipeline: u32 = Id.pipeline,
    core: u32 = 0,
    ext_data_length: u32 = 0,
};
const Config = extern struct {
    size: u32 = 36,
    cmd: u32 = 0,
    periods_sink: u32,
    periods_source: u32,
    reserved1: u32 = 0,
    frame_fmt: u32 = frame_s32,
    xrun_action: u32 = 0,
    reserved: [2]u32 = @splat(0),
};
const DaiComponent = extern struct {
    comp: Component = .{ .size = @sizeOf(DaiComponent), .cmd = Command.comp_new, .id = Id.microphones, .kind = 2 },
    config: Config = .{ .periods_sink = 2, .periods_source = 0 },
    direction: u32 = capture_direction,
    dai_index: u32 = 0,
    dai_type: u32 = dai_dmic,
    reserved: u32 = 0,
};
const HostComponent = extern struct {
    comp: Component = .{ .size = @sizeOf(HostComponent), .cmd = Command.comp_new, .id = Id.host, .kind = 1 },
    config: Config = .{ .periods_sink = 0, .periods_source = 2 },
    direction: u32 = capture_direction,
    no_irq: u32 = 0,
    dmac_config: u32 = 0,
};
const Buffer = extern struct {
    comp: Component = .{ .size = @sizeOf(Buffer), .cmd = Command.buffer_new, .id = Id.buffer, .kind = 12 },
    /// Two periods of 1 ms.
    bytes: u32 = 2 * frame_bytes * rate / 1000,
    /// RAM, high performance, DMA, cached: as Intel's own topologies.
    caps: u32 = 0x71,
    flags: u32 = 0,
    reserved: u32 = 0,
};
const Pipeline = extern struct {
    size: u32 = @sizeOf(Pipeline),
    cmd: u32 = Command.pipe_new,
    comp_id: u32 = Id.scheduler,
    pipeline_id: u32 = Id.pipeline,
    /// The microphones' side paces the pipeline.
    sched_id: u32 = Id.microphones,
    core: u32 = 0,
    period_us: u32 = 1000,
    priority: u32 = 0,
    period_mips: u32 = 5000,
    frames_per_sched: u32 = 0,
    xrun_limit_us: u32 = 0,
    /// The DSP's timer.
    time_domain: u32 = 1,
};
const Connect = extern struct {
    size: u32 = @sizeOf(Connect),
    cmd: u32 = Command.comp_connect,
    source: u32,
    sink: u32,
};
/// PIPE_COMPLETE and the stream triggers: a header and one number.
const OnId = extern struct { size: u32 = @sizeOf(OnId), cmd: u32, id: u32 };

const Pdm = extern struct {
    reserved0: u32 = 0,
    id: u16,
    enable_a: u16 = 0,
    enable_b: u16 = 0,
    polarity_a: u16 = 0,
    polarity_b: u16 = 0,
    clk_edge: u16 = 0,
    skew: u16 = 0,
    reserved: [3]u16 = @splat(0),
};
const DaiConfig = extern struct {
    size: u32 = @sizeOf(DaiConfig),
    cmd: u32 = Command.dai_config,
    dai_type: u32 = dai_dmic,
    dai_index: u32 = 0,
    format: u16 = 0,
    group_id: u8 = 0,
    flags: u8 = 0,
    reserved: [8]u32 = @splat(0),
    // The microphones: the settings Intel ships for laptops. From them the
    // firmware picks the clock (within what common microphones take), the
    // decimation and the filters.
    dmic_reserved0: u32 = 0,
    driver_version: u32 = 1,
    clock_min: u32 = 2_400_000,
    clock_max: u32 = 4_800_000,
    fifo_rate: u32 = rate,
    dmic_reserved1: u32 = 0,
    fifo_bits: u16 = 32,
    fifo_bits_b: u16 = 32,
    duty_min: u16 = 40,
    duty_max: u16 = 60,
    pdm_active: u32 = 1,
    wake_up_us: u32 = 0,
    min_clock_on_us: u32 = 0,
    unmute_ramp_ms: u32 = 200,
    dmic_reserved2: [5]u32 = @splat(0),
    pdm: [4]Pdm = .{ .{ .id = 0 }, .{ .id = 0 }, .{ .id = 0 }, .{ .id = 0 } },
};
const PcmParams = extern struct {
    size: u32 = @sizeOf(PcmParams),
    cmd: u32 = Command.pcm_params,
    comp_id: u32 = Id.host,
    flags: u32 = 0,
    reserved: [2]u32 = @splat(0),
    params_size: u32 = @sizeOf(PcmParams) - 24,
    buffer_size: u32 = 28, // (sizeof sof_ipc_host_buffer, with this field)
    page_table: u32,
    pages: u32 = Memory.ring_pages,
    ring_bytes: u32 = ring_bytes,
    buffer_reserved: [3]u32 = @splat(0),
    direction: u32 = capture_direction,
    frame_fmt: u32 = frame_s32,
    buffer_fmt: u32 = 0,
    rate: u32 = rate,
    stream_tag: u16,
    channels: u16 = channels_n,
    valid_bytes: u16 = 4,
    container_bytes: u16 = 4,
    period_bytes: u32 = period_bytes,
    /// No position messages: the DMA's own counter is read.
    no_position: u16 = 1,
    cont_update: u8 = 0,
    reserved0: u8 = 0,
    ext_data_length: u16 = 0,
    reserved1: [2]u8 = @splat(0),
    chmap: [8]u16 = @splat(0),
};
comptime {
    // (the sizes the firmware compares or copies)
    std.debug.assert(@sizeOf(Component) == 28 and @sizeOf(Config) == 36 and @sizeOf(DaiComponent) == 80);
    std.debug.assert(@sizeOf(HostComponent) == 76 and @sizeOf(Buffer) == 44 and @sizeOf(Pipeline) == 48);
    std.debug.assert(@sizeOf(Pdm) == 24 and @sizeOf(DaiConfig) == 216 and @sizeOf(PcmParams) == 108);
}

pub const Settings = struct { pdm: u8 = 0, page_table: u32, stream_tag: u16 };
pub const setup_messages = 10;

/// Message `n` of those that build and start the pipeline, in the order the
/// firmware needs: a part before what refers to it, the microphones'
/// settings after their part. The host's stream must run before the last.
pub fn message(n: usize, s: Settings, out: *[message_max]u8) []const u8 {
    return switch (n) {
        0 => put(out, DaiComponent{}),
        1 => put(out, Buffer{}),
        2 => put(out, HostComponent{}),
        3 => put(out, Pipeline{}),
        4 => put(out, Connect{ .source = Id.microphones, .sink = Id.buffer }),
        5 => put(out, Connect{ .source = Id.buffer, .sink = Id.host }),
        6 => blk: {
            var c: DaiConfig = .{};
            c.pdm[0] = .{ .id = s.pdm, .enable_a = 1, .enable_b = 1 };
            break :blk put(out, c);
        },
        7 => put(out, OnId{ .cmd = Command.pipe_complete, .id = Id.scheduler }),
        8 => put(out, PcmParams{ .page_table = s.page_table, .stream_tag = s.stream_tag }),
        9 => put(out, OnId{ .cmd = Command.trigger_start, .id = Id.host }),
        else => unreachable,
    };
}
fn put(out: *[message_max]u8, value: anytype) []const u8 {
    const b = std.mem.asBytes(&value);
    @memcpy(out[0..b.len], b);
    return out[0..b.len];
}

// ── Memory shared with the device ───────────────────────────────────────────

/// 20 ms of 48 kHz stereo in 32-bit samples.
pub const period_bytes = 20 * rate / 1000 * frame_bytes;
pub const ring_periods = 16;
pub const ring_bytes = ring_periods * period_bytes;

pub const Memory = struct {
    pub const ring_pages = ring_bytes / 4096;
    /// (sof-tgl.ri 2.2 is 128 pages)
    pub const firmware_pages = 160;
    pub const pages = 4 + ring_pages + firmware_pages;
    // A page each: the loader's buffer list (256 entries at most), the
    // capture streams' two, the ring's page table, and a page that the
    // stream which only keeps the link awake writes to.
    const loader_list = 0;
    const capture_list = 4096;
    const spare_list = 4096 + 2048;
    const page_table = 2 * 4096;
    const spare = 3 * 4096;
    const ring = 4 * 4096;
    const firmware = ring + ring_bytes;

    /// The processor's and the device's address of the same `pages` pages,
    /// page aligned; the device's ends below 4 GiB.
    cpu: [*]align(4096) u8,
    dma: u64,
};
comptime {
    std.debug.assert(ring_bytes % 4096 == 0 and Memory.firmware_pages <= 256);
}

// ── Registers ───────────────────────────────────────────────────────────────

pub const Bar = enum { hda, dsp };

// PCI configuration space.
const pgctl = 0x44;
const pgctl_no_power_gating = 1 << 2;
const cgctl = 0x48;
const cgctl_clock_gating = 1 << 1;

// HD Audio (BAR 0).
const gcap = 0x00;
const llch = 0x14;
const em2 = 0x1030;
const em2_l1 = 1 << 13;
const ltrp = 0x1048;
const dpib = 0x1084;
const sd_base = 0x80;
const sd_step = 0x20;
const Sd = struct {
    const ctl = 0x00;
    const sts = 0x03;
    const lpib = 0x04;
    const cbl = 0x08;
    const lvi = 0x0c;
    const fmt = 0x12;
    const bdpl = 0x18;
    const bdpu = 0x1c;
    const reset = 1;
    const run = 2;
};
const gprocen = 1 << 30;
/// 48 kHz, 32-bit containers with 32 bits, two channels.
const fmt_capture = 0x0041;
/// What Intel's loader uses: the ROM looks at bytes only.
const fmt_loader = 0x0040;

// The DSP (BAR 4).
const adspcs = 0x04;
const hipctdr = 0xc0;
const hipctda = 0xc4;
const hipcidr = 0xd0;
const hipcida = 0xd4;
const rom_status = 0x80000;
const rom_error = 0x80004;
const core0 = struct {
    const reset = 1 << 0;
    const stall = 1 << 8;
    const power = 1 << 16;
    const powered = 1 << 24;
};
const busy = 1 << 31;
const state_mask = 0xff_ffff;
const init_done = 1;
const fw_entered = 5;

// ── The device ──────────────────────────────────────────────────────────────

/// `Io` has: read8/16/32(bar, offset), write8/16/32(bar, offset, value),
/// config32(offset), writeConfig32(offset, value), nowUs(), delay(us),
/// barrier() and print(format, args), one line of the log.
pub fn Device(comptime Io: type) type {
    return struct {
        io: *Io,
        mem: Memory,
        fw: Firmware,
        /// Which PDM controller the microphones are on.
        pdm: u8 = 0,

        state: State = .idle,
        deadline: u64 = 0,
        began: u64 = 0,
        copied: usize = 0,
        attempts: u8 = 0,
        again: bool = false,
        next_message: usize = 0,
        waiting: bool = false,
        last_command: u32 = 0,
        notices: u32 = 0,

        pp: u32 = 0,
        spib: u32 = 0,
        loader: u32 = 0,
        capture: u32 = 0,
        loader_tag: u32 = 0,
        capture_tag: u32 = 0,
        playback_run: u32 = 0,
        saved: ?Saved = null,

        /// Bytes captured since the stream started, and where in the ring
        /// the DMA was then.
        total: u64 = 0,
        last_pos: u32 = 0,
        moved_at: u64 = 0,
        still: u16 = 0,
        use_lpib: bool = false,
        taken: u64 = 0,
        lost: u64 = 0,
        reported: bool = false,
        level: [2]Level = .{ .{}, .{} },

        const Self = @This();
        const State = enum {
            /// Not started, or given up on.
            idle,
            dead,
            copy,
            power_down,
            power_up,
            leave_reset,
            rom_answer,
            rom_init,
            load,
            fw_ready,
            setup,
            running,
            closing,
            pause,
        };
        const Saved = struct { pgctl: u32, cgctl: u32, em2: u32, ltrp: u8, ppctl: u32 };
        pub const StartError = error{ NoStreams, NoDecoupling, NoRegisters };

        // ── Start ──

        /// Checks that this controller has what is needed (reads only) and
        /// begins. `step` does the rest.
        pub fn start(d: *Self) StartError!void {
            d.state = .dead;
            const caps = d.io.read16(.hda, gcap);
            const inputs: u32 = (caps >> 8) & 0xf;
            const outputs: u32 = (caps >> 12) & 0xf;
            if (caps == 0xffff) return error.NoRegisters;
            if (inputs < 3 or outputs < 2) return error.NoStreams;
            // The playback driver has the first output and at most the first
            // input; the codec's input may carry link tag 2. So: the second
            // output and the third input.
            d.capture = 2;
            d.loader = inputs + 1;
            d.capture_tag = 3;
            d.loader_tag = 2;
            d.pp = 0;
            d.spib = 0;
            var at: u32 = d.io.read16(.hda, llch);
            for (0..10) |_| {
                if (at < 0x40 or at > 0x3f00 or at % 4 != 0) break;
                const head = d.io.read32(.hda, at);
                if (head == 0xffff_ffff) break;
                switch ((head >> 16) & 0xfff) {
                    3 => d.pp = at,
                    4 => d.spib = at,
                    else => {},
                }
                at = head & 0xffff;
            }
            if (d.pp == 0 or d.spib == 0) return error.NoDecoupling;
            const cs = d.io.read32(.dsp, adspcs);
            if (cs == 0xffff_ffff) return error.NoRegisters;
            d.io.print("streams {d} in, {d} out; PPCTL {x} at {x}, SPIB at {x}, ADSPCS {x}, D0I3C {x}", .{
                inputs, outputs, d.io.read32(.hda, d.pp + 4), d.pp, d.spib, cs, d.io.read8(.hda, ltrp + 2),
            });
            d.began = d.io.nowUs();
            d.copied = 0;
            d.state = .copy;
        }

        pub fn failedForGood(d: *const Self) bool {
            return d.state == .dead;
        }

        // ── One step ──

        pub fn step(d: *Self) void {
            const now = d.io.nowUs();
            switch (d.state) {
                .idle, .dead => return,
                .copy => {
                    // (in pieces: half a megabyte at once is a long step)
                    const n = @min(d.fw.payload.len - d.copied, 32 << 10);
                    @memcpy(d.mem.cpu[Memory.firmware + d.copied ..][0..n], d.fw.payload[d.copied..][0..n]);
                    d.copied += n;
                    if (d.copied == d.fw.payload.len) d.attempt();
                },
                .power_down => if (d.io.read32(.dsp, adspcs) & core0.powered == 0) d.powerUp() else if (now >= d.deadline) d.fail("the DSP does not power down"),
                .power_up => if (d.io.read32(.dsp, adspcs) & core0.powered != 0) d.release() else if (now >= d.deadline) d.fail("the DSP does not power up"),
                .leave_reset => {
                    if (d.io.read32(.dsp, adspcs) & core0.reset == 0) {
                        d.changeDsp(adspcs, core0.stall, 0);
                        d.enter(.rom_answer, 500_000);
                    } else if (now >= d.deadline) d.fail("the DSP does not leave reset");
                },
                .rom_answer => if (d.io.read32(.dsp, hipcida) & busy != 0) {
                    d.io.write32(.dsp, hipcida, busy);
                    d.enter(.rom_init, 300_000);
                } else if (now >= d.deadline) d.fail("the DSP's ROM does not answer"),
                .rom_init => if (d.io.read32(.dsp, rom_status) & state_mask == init_done) {
                    d.changeSd(d.loader, Sd.run, Sd.run);
                    d.enter(.load, 3_000_000);
                } else if (now >= d.deadline) d.fail("the DSP's ROM does not start"),
                .load => {
                    const status = d.io.read32(.dsp, rom_status);
                    if (status & state_mask == fw_entered) {
                        d.loaded();
                    } else if (status & busy != 0) {
                        d.fail("the DSP refused the firmware");
                    } else if (now >= d.deadline) d.fail("the firmware does not start");
                },
                .fw_ready => {
                    d.listen();
                    if (d.state == .fw_ready and now >= d.deadline) d.fail("the firmware does not report");
                },
                .setup => d.setup(now),
                .running => {
                    d.listen();
                    if (d.state == .running) d.watch(now);
                },
                .closing => if (d.io.read32(.dsp, adspcs) & core0.powered == 0 or now >= d.deadline) d.restore(),
                .pause => if (now >= d.deadline) d.attempt(),
            }
        }

        fn enter(d: *Self, state: State, wait_us: u64) void {
            d.state = state;
            d.deadline = d.io.nowUs() + wait_us;
        }

        fn change(d: *Self, bar: Bar, off: u32, mask: u32, value: u32) void {
            d.io.write32(bar, off, (d.io.read32(bar, off) & ~mask) | value);
        }
        fn changeDsp(d: *Self, off: u32, mask: u32, value: u32) void {
            d.change(.dsp, off, mask, value);
        }
        fn changeConfig(d: *Self, off: u32, mask: u32, value: u32) void {
            d.io.writeConfig32(off, (d.io.config32(off) & ~mask) | value);
        }

        // ── Booting the firmware ──

        fn attempt(d: *Self) void {
            d.attempts += 1;
            d.next_message = 0;
            d.waiting = false;
            const s: Saved = .{
                .pgctl = d.io.config32(pgctl),
                .cgctl = d.io.config32(cgctl),
                .em2 = d.io.read32(.hda, em2),
                .ltrp = d.io.read8(.hda, ltrp),
                .ppctl = d.io.read32(.hda, d.pp + 4),
            };
            d.saved = s;
            d.playback_run = d.io.read32(.hda, sdAt(d.loader - 1)) & Sd.run;
            // No clock or power gating and no low-power link while it boots.
            d.changeConfig(cgctl, cgctl_clock_gating, 0);
            d.change(.hda, em2, em2_l1, 0);
            d.changeConfig(pgctl, pgctl_no_power_gating, pgctl_no_power_gating);
            d.change(.hda, d.pp + 4, gprocen, gprocen);

            const size: u32 = @intCast(d.fw.payload.len);
            if (!d.prepare(d.loader, d.loader_tag, fmt_loader, Memory.loader_list, Memory.firmware, size, 4096)) return d.fail("the loader's stream does not reset");
            d.change(.hda, d.spib + 4, @as(u32, 1) << @intCast(d.loader), @as(u32, 1) << @intCast(d.loader));
            d.io.write32(.hda, d.spib + 8 + 8 * d.loader, size);
            // A capture stream that runs meanwhile, and a longer latency
            // allowance: Intel's way to keep the link from drawing too
            // little and too much current by turns during the load.
            if (!d.prepare(d.capture, d.capture_tag, fmt_loader, Memory.spare_list, Memory.spare, 4096, 2048)) return d.fail("the capture stream does not reset");
            d.io.write8(.hda, ltrp, (s.ltrp & 0x80) | 95);
            d.changeSd(d.capture, Sd.run, Sd.run);

            if (d.io.read32(.dsp, adspcs) & core0.powered != 0) {
                // (left on by whoever had it before)
                d.reset();
                d.enter(.power_down, 50_000);
            } else d.powerUp();
        }

        fn powerUp(d: *Self) void {
            d.changeDsp(adspcs, core0.power, core0.power);
            d.enter(.power_up, 50_000);
        }

        fn release(d: *Self) void {
            // The serial ports' pins as inputs, so none drives a line.
            for (0..3) |i| d.changeDsp(@intCast(0x10004 + 0x1000 * i), 3 << 24, 3 << 24);
            // To the ROM: forget any firmware kept, load from this stream.
            d.io.write32(.dsp, hipcidr, busy | 0x0100_4000 | ((d.loader_tag - 1) << 9));
            d.changeDsp(adspcs, core0.reset, 0);
            d.enter(.leave_reset, 50_000);
        }

        fn loaded(d: *Self) void {
            d.closeStreams();
            const s = d.saved.?;
            d.io.write8(.hda, ltrp, s.ltrp);
            // The firmware manages its clocks and power from here. The link
            // stays out of its low-power state: capture would lose sound.
            d.changeConfig(cgctl, cgctl_clock_gating, cgctl_clock_gating);
            d.changeConfig(pgctl, pgctl_no_power_gating, 0);
            d.enter(.fw_ready, 3_000_000);
        }

        // ── Messages ──

        /// Take the DSP's own messages: "ready", notices, or its last word.
        fn listen(d: *Self) void {
            const v = d.io.read32(.dsp, hipctdr);
            if (v & busy == 0) return;
            if (v & 0x0fff_f000 == 0x0dea_d000) return d.fail("the firmware stopped");
            const cmd = d.io.read32(.dsp, d.fw.from_dsp + 4);
            if (d.state == .fw_ready and cmd == Command.fw_ready) {
                const version = d.io.read32(.dsp, d.fw.from_dsp + 28);
                const abi = d.io.read32(.dsp, d.fw.from_dsp + 64);
                d.answer();
                if (abi >> 24 != ipc_major) return d.fail("the firmware speaks another language");
                d.io.print("firmware {d}.{d} running (ABI {x}) after {d} ms", .{
                    version & 0xffff, version >> 16, abi, (d.io.nowUs() - d.began) / 1000,
                });
                d.enter(.setup, 0);
                return;
            }
            d.notices += 1;
            if (d.notices <= 4) d.io.print("notice {x} from the firmware ({x} {x} {x})", .{
                cmd, d.io.read32(.dsp, d.fw.from_dsp + 8), d.io.read32(.dsp, d.fw.from_dsp + 12), d.io.read32(.dsp, d.fw.from_dsp + 16),
            });
            d.answer();
        }
        fn answer(d: *Self) void {
            d.io.write32(.dsp, hipctdr, busy);
            d.io.write32(.dsp, hipctda, busy);
        }

        fn setup(d: *Self, now: u64) void {
            if (d.waiting) {
                if (d.io.read32(.dsp, hipcida) & busy == 0) {
                    d.listen();
                    if (d.state == .setup and now >= d.deadline) d.fail("the firmware does not answer");
                    return;
                }
                const size = d.io.read32(.dsp, d.fw.to_dsp);
                const code: i32 = @bitCast(d.io.read32(.dsp, d.fw.to_dsp + 8));
                d.io.write32(.dsp, hipcida, busy);
                d.waiting = false;
                if (size < 12 or code != 0) {
                    d.io.print("message {x} refused: {d} (answer of {d} bytes)", .{ d.last_command, code, size });
                    // (it would be refused again)
                    d.attempts = max_attempts;
                    return d.fail("the firmware refused the pipeline");
                }
                d.next_message += 1;
                if (d.next_message == setup_messages) {
                    d.moved_at = now;
                    d.still = 0;
                    d.io.print("microphones on: 48 kHz, 2 channels, PDM {d}, {d} ms after the start", .{ d.pdm, (now - d.began) / 1000 });
                    d.state = .running;
                }
                return;
            }
            if (d.io.read32(.dsp, hipcidr) & busy != 0) {
                if (now >= d.deadline and d.deadline != 0 and now - d.deadline > 500_000) d.fail("the message box stays busy");
                return;
            }
            // The host's stream is ready before the firmware hears of it, and
            // runs before the firmware may write to it.
            if (d.next_message == 8 and !d.openCapture()) return d.fail("the capture stream does not reset");
            if (d.next_message == 9) d.changeSd(d.capture, Sd.run, Sd.run);
            var buffer: [message_max]u8 align(4) = undefined;
            const m = message(d.next_message, .{
                .pdm = d.pdm,
                .page_table = @intCast(d.mem.dma + Memory.page_table),
                .stream_tag = @intCast(d.capture_tag),
            }, &buffer);
            var i: u32 = 0;
            while (i < m.len) : (i += 4) d.io.write32(.dsp, d.fw.to_dsp + i, get32(m, i));
            d.last_command = get32(m, 4);
            d.io.write32(.dsp, hipcidr, busy);
            d.waiting = true;
            d.deadline = d.io.nowUs() + 500_000;
        }

        // ── Streams ──

        fn sdAt(index: u32) u32 {
            return sd_base + sd_step * index;
        }
        /// CTL is three bytes; the fourth is STS, where a one clears a flag.
        fn changeSd(d: *Self, index: u32, mask: u32, value: u32) void {
            const at = sdAt(index);
            d.io.write32(.hda, at, (d.io.read32(.hda, at) & 0x00ff_ffff & ~mask) | value);
        }
        fn waitSd(d: *Self, index: u32, bit: u32, value: u32) bool {
            for (0..100) |_| {
                if (d.io.read32(.hda, sdAt(index)) & bit == value) return true;
                d.io.delay(3);
            }
            return false;
        }
        fn resetStream(d: *Self, index: u32) bool {
            d.changeSd(index, Sd.run | 0x1c, 0);
            if (!d.waitSd(index, Sd.run, 0)) return false;
            d.io.write8(.hda, sdAt(index) + Sd.sts, 0x1c);
            d.changeSd(index, Sd.reset, Sd.reset);
            if (!d.waitSd(index, Sd.reset, Sd.reset)) return false;
            d.changeSd(index, Sd.reset, 0);
            return d.waitSd(index, Sd.reset, 0);
        }

        /// A stream of `size` bytes at `data`, listed at `list` in pieces,
        /// the DSP's instead of the link's. Not running yet.
        fn prepare(d: *Self, index: u32, tag: u32, format: u16, list: u32, data: u32, size: u32, piece: u32) bool {
            const at = sdAt(index);
            const bit = @as(u32, 1) << @intCast(index);
            d.change(.hda, d.pp + 4, bit, bit);
            if (!d.resetStream(index)) return false;
            const entries: [*]volatile u32 = @ptrCast(@alignCast(d.mem.cpu + list));
            var n: u32 = 0;
            while (n * piece < size) : (n += 1) {
                const a = d.mem.dma + data + n * piece;
                entries[n * 4] = @truncate(a);
                entries[n * 4 + 1] = @truncate(a >> 32);
                entries[n * 4 + 2] = @min(piece, size - n * piece);
                entries[n * 4 + 3] = 0;
            }
            d.io.barrier();
            d.changeSd(index, 0xf << 20, tag << 20);
            d.io.write32(.hda, at + Sd.cbl, size);
            d.io.write16(.hda, at + Sd.fmt, format);
            d.io.write16(.hda, at + Sd.lvi, @intCast(n - 1));
            d.io.write32(.hda, at + Sd.bdpl, @truncate(d.mem.dma + list));
            d.io.write32(.hda, at + Sd.bdpu, @truncate((d.mem.dma + list) >> 32));
            return true;
        }

        fn closeStream(d: *Self, index: u32) void {
            const at = sdAt(index);
            _ = d.resetStream(index);
            d.io.write32(.hda, at + Sd.bdpl, 0);
            d.io.write32(.hda, at + Sd.bdpu, 0);
            d.changeSd(index, 0x00ff_ffff, 0);
            d.change(.hda, d.pp + 4, @as(u32, 1) << @intCast(index), 0);
        }
        fn closeStreams(d: *Self) void {
            d.closeStream(d.loader);
            d.change(.hda, d.spib + 4, @as(u32, 1) << @intCast(d.loader), 0);
            d.closeStream(d.capture);
        }

        fn openCapture(d: *Self) bool {
            @memset(d.mem.cpu[Memory.ring..][0..ring_bytes], 0);
            pageTable(d.mem.cpu[Memory.page_table..][0..4096], d.mem.dma + Memory.ring);
            d.total = 0;
            d.last_pos = 0;
            d.taken = 0;
            d.use_lpib = false;
            d.reported = false;
            d.level = .{ .{}, .{} };
            return d.prepare(d.capture, d.capture_tag, fmt_capture, Memory.capture_list, Memory.ring, ring_bytes, period_bytes);
        }

        /// 20-bit page numbers, packed.
        fn pageTable(table: []u8, address: u64) void {
            @memset(table, 0);
            for (0..Memory.ring_pages) |i| {
                const page: u32 = @truncate((address >> 12) + i);
                const at = i * 5 / 2;
                const shift: u5 = if (i % 2 == 1) 4 else 0;
                std.mem.writeInt(u32, table[at..][0..4], get32(table, at) | (page << shift), .little);
            }
        }

        // ── Capturing ──

        /// Follow the DMA. It stands still only when something broke.
        fn watch(d: *Self, now: u64) void {
            var pos = d.io.read32(.hda, if (d.use_lpib) sdAt(d.capture) + Sd.lpib else dpib + 0x20 * d.capture);
            if (!d.use_lpib and d.total == 0 and pos == 0 and now - d.moved_at > 100_000) {
                // (a position register that stays at 0 beside one that moves)
                pos = d.io.read32(.hda, sdAt(d.capture) + Sd.lpib);
                d.use_lpib = pos != 0;
            }
            pos %= ring_bytes;
            if (pos != d.last_pos) {
                d.total += (pos + ring_bytes - d.last_pos) % ring_bytes;
                d.last_pos = pos;
                d.moved_at = now;
                d.still = 0;
            } else {
                // (seen still several times: one look, long after the last,
                // can find a moving counter at the same place)
                d.still +|= 1;
                if (d.still > 20 and now - d.moved_at > 1_000_000) return d.fail("the capture stopped");
            }
            if (!d.reported and d.total > 100 * period_bytes) {
                d.reported = true;
                d.io.print("captured {d} periods, peak {d} left, {d} right (of 32767); position from {s}; playback stream {s}", .{
                    d.total / period_bytes,             d.level[0].peak,                                                                                             d.level[1].peak,
                    if (d.use_lpib) "LPIB" else "DPIB", if (d.playback_run != 0 and d.io.read32(.hda, sdAt(d.loader - 1)) & Sd.run == 0) "STOPPED" else "as before",
                });
            }
        }

        /// Microphones that give more than silence: worth listening to.
        pub fn live(d: *const Self) bool {
            return d.state == .running and d.total != 0 and (d.level[0].heard or d.level[1].heard);
        }

        /// The next 20 ms, when they are there.
        pub fn take(d: *Self, out: *[1920]i16) bool {
            if (d.state != .running) return false;
            // (the counter can be a little ahead of what is in memory)
            const done = (d.total -| 512) / period_bytes;
            if (d.taken >= done) return false;
            if (done - d.taken > ring_periods - 2) {
                d.lost += done - 1 - d.taken;
                d.taken = done - 1;
            }
            const at = Memory.ring + (d.taken % ring_periods) * period_bytes;
            const in: *const [1920]i32 = @ptrCast(@alignCast(d.mem.cpu + at));
            d.taken += 1;
            for (0..960) |i| for (0..2) |c| {
                out[2 * i + c] = d.level[c].run(in[2 * i + c]);
            };
            // One microphone only: on both sides, or it would be half as loud.
            if (d.level[0].heard != d.level[1].heard) {
                const good: usize = if (d.level[0].heard) 0 else 1;
                for (0..960) |i| out[2 * i + 1 - good] = out[2 * i + good];
            }
            return true;
        }

        // ── Failure ──

        const max_attempts = 3;

        /// Say what is known, put the DSP back to sleep and the controller as
        /// it was, and try again a few times.
        fn fail(d: *Self, why: []const u8) void {
            const io = d.io;
            io.print("{s}", .{why});
            io.print("  ADSPCS {x}, ROM {x} error {x}, IPC {x} {x} {x} {x}, PPCTL {x}", .{
                io.read32(.dsp, adspcs),  io.read32(.dsp, rom_status), io.read32(.dsp, rom_error),
                io.read32(.dsp, hipctdr), io.read32(.dsp, hipctda),    io.read32(.dsp, hipcidr),
                io.read32(.dsp, hipcida), io.read32(.hda, d.pp + 4),
            });
            io.print("  loader CTL {x} LPIB {x}, capture CTL {x} LPIB {x} DPIB {x}, message {d} ({x}), attempt {d}", .{
                io.read32(.hda, sdAt(d.loader)),          io.read32(.hda, sdAt(d.loader) + Sd.lpib),
                io.read32(.hda, sdAt(d.capture)),         io.read32(.hda, sdAt(d.capture) + Sd.lpib),
                io.read32(.hda, dpib + 0x20 * d.capture), d.next_message,
                d.last_command,                           d.attempts,
            });
            // (a long good run earns its attempts back)
            if (d.state == .running and d.total > 60 * rate * frame_bytes) d.attempts = 0;
            d.again = d.attempts < max_attempts;
            d.close();
        }
        fn close(d: *Self) void {
            d.reset();
            d.closeStreams();
            d.enter(.closing, 50_000);
        }
        fn reset(d: *Self) void {
            d.changeDsp(adspcs, 0, core0.stall);
            d.changeDsp(adspcs, 0, core0.reset);
            for (0..100) |_| {
                if (d.io.read32(.dsp, adspcs) & core0.reset != 0) break;
                d.io.delay(3);
            }
            d.changeDsp(adspcs, core0.power, 0);
        }
        fn restore(d: *Self) void {
            if (d.saved) |s| {
                d.change(.hda, d.pp + 4, gprocen, s.ppctl & gprocen);
                d.io.write8(.hda, ltrp, s.ltrp);
                d.change(.hda, em2, em2_l1, s.em2 & em2_l1);
                d.changeConfig(pgctl, pgctl_no_power_gating, s.pgctl & pgctl_no_power_gating);
                d.changeConfig(cgctl, cgctl_clock_gating, s.cgctl & cgctl_clock_gating);
                d.saved = null;
            }
            if (d.again) return d.enter(.pause, 200_000);
            d.state = .dead;
            d.io.print("the DSP is off again; the speakers' registers are as they were", .{});
        }

        /// Off, whatever it was doing (`step` finishes it).
        pub fn stop(d: *Self) void {
            switch (d.state) {
                .idle, .dead => {},
                .copy, .pause => d.state = .dead,
                else => {
                    d.again = false;
                    d.close();
                },
            }
        }
    };
}

// ── Level ───────────────────────────────────────────────────────────────────

/// One channel from the microphone's 32 bits to the 16 the rest works with.
/// Speech arrives some 50 dB below full scale and with a constant offset, so:
/// a 40 Hz high-pass, then 20 dB (what Intel's laptop topologies do on the
/// DSP), in 32 bits, before the low half goes.
pub const Level = struct {
    const w = 2.0 * std.math.pi * 40.0 / @as(comptime_float, rate);
    const alpha = @sin(w) / std.math.sqrt2;
    const b0 = (1.0 + @cos(w)) / 2.0 / (1.0 + alpha);
    const a1 = -2.0 * @cos(w) / (1.0 + alpha);
    const a2 = (1.0 - alpha) / (1.0 + alpha);
    pub const gain = 10.0;

    s1: f64 = 0,
    s2: f64 = 0,
    /// Samples so far, up to `settle`: the start is a step, not sound.
    seen: u32 = 0,
    peak: u16 = 0,
    heard: bool = false,

    const settle = rate;
    /// A microphone's own noise is above this; a wire with no microphone is
    /// a constant, which the high-pass removes.
    const floor = 4;

    pub fn run(l: *Level, sample: i32) i16 {
        const x: f64 = @floatFromInt(sample);
        const y = b0 * x + l.s1;
        l.s1 = -2.0 * b0 * x - a1 * y + l.s2;
        l.s2 = b0 * x - a2 * y;
        const v: i16 = @intFromFloat(std.math.clamp(@round(y * gain / 65536.0), -32768, 32767));
        if (l.seen < settle) {
            l.seen += 1;
            return v;
        }
        l.peak = @max(l.peak, @abs(v));
        if (@abs(v) >= floor) l.heard = true;
        return v;
    }
};

test {
    _ = @import("intel_dsp_test.sig");
}
