//! Consolidated SB0 native userspace ABI (`sb0_abi`).
//!
//! This is the wire contract shared by SB0 kernels (Galaxy, Nexus), generated
//! SB0X applications, and userspace personality libraries. It deliberately has
//! no kernel imports and all layouts are fixed at comptime. ZPM publishes it
//! (MIT) so public repositories can build SB0 apps; kernels import this file
//! from their pinned ZPM instead of carrying a copy.
//!
//! Versioning. ABI_VERSION is the handshake contract and changes only on an
//! incompatible break. ABI_REVISION counts additive revisions of that version:
//! new opcodes, device operations and feature bits that an older kernel
//! answers with `not_supported`. A process learns what its kernel implements
//! from BootHandoffBlock.abi_revision and the Feature bits, never by probing.
//!
//!   revision 0  classic v0 (queues, threads, channels, display, input,
//!               audio, storage read/write, QUIC net_obj).
//!   revision 1  server parity: TCP on the net_obj handle (DeviceIoOp
//!               0x0060-0x0067), storage flush (0x0033) and window flags,
//!               entropy_fill (0x0a00), time_wall (0x0804), feature bits
//!               7-10, BootHandoffBlock.abi_revision, app arguments
//!               (BootHandoffBlock.args_base/args_size), and EL0 may read
//!               the virtual counter (CNTVCT_EL0 / CNTFRQ_EL0; time_now
//!               stays the portable monotonic clock).
//!   revision 2  tcp_pair (DeviceIoOp 0x0068, feature bit 11): a connected
//!               pair of in-process TCP connection ids, so one thread can
//!               wake another that waits in tcp_poll (socketpair).

/// Runtime syscall/BHB ABI version — the kernel↔process handshake contract
/// (Boot Handoff Block version, process_info result). Independent of the SB0X
/// container format version below.
pub const ABI_VERSION: u16 = 0;
/// Additive revision of ABI_VERSION this file describes (see above).
pub const ABI_REVISION: u16 = 2;
/// SB0X container format version — the on-disk image layout emitted by the Sig
/// compiler's SB0 link backend (src/link/Sb0Format.sig) and consumed by the
/// kernel loader (src/kernel/sb0x.sig). This is the SINGLE format the toolchain
/// produces; the loader accepts exactly it. Kept in sync with zpm
/// src/platform/sb0x/format.sig (SB0X_FORMAT_VERSION / SB0X_ABI_VERSION).
pub const SB0X_FORMAT_VERSION: u8 = 1;
pub const SB0X_ABI_VERSION: u16 = 1;
pub const BHB_MAGIC: u32 = 0x53423048; // "SB0H"
pub const SB0X_MAGIC: [4]u8 = .{ 'S', 'B', '0', 'X' };
pub const PAGE_SIZE: u64 = 4096;
pub const MAX_SEGMENTS: usize = 8;
pub const MAX_HANDLES: usize = 256;
pub const DEBUG_TRACE_MODEL: u64 = 1;
pub const DEBUG_TRACE_RECORD_BYTES: usize = 64;
pub const DEBUG_TRACE_GAP_BIT: u64 = @as(u64, 1) << 63;

pub const Handle = u32;
pub const HANDLE_INVALID: Handle = 0;

pub const HandleType = enum(u8) {
    none = 0,
    mem_obj = 1,
    queue = 2,
    event = 3,
    fence = 4,
    thread = 5,
    channel = 6,
    storage_obj = 7,
    net_obj = 8,
    display_surface = 9,
    gpu_context = 10,
    timer_obj = 11,
    process = 12,

    // Consolidated Nevo device extensions. These values consume previously
    // unused tags without changing any classic v0 layout or opcode.
    input_device = 13,
    audio_stream = 14,
    storage_device = 15,
};

pub const HandleCaps = packed struct(u16) {
    read: bool = false,
    write: bool = false,
    execute: bool = false,
    map: bool = false,
    signal: bool = false,
    wait: bool = false,
    submit: bool = false,
    delegate: bool = false,
    destroy: bool = false,
    _reserved: u7 = 0,
};

pub const HandleEntry = extern struct {
    handle_type: HandleType = .none,
    _pad: u8 = 0,
    caps: HandleCaps = .{},
    resource_id: u32 = 0,
    generation: u32 = 0,
};

pub const HandleTable = extern struct {
    entries: [MAX_HANDLES]HandleEntry = @splat(HandleEntry{}),
    count: u32 = 0,
    generation: u32 = 0,
};

pub const SB0Error = enum(u32) {
    success = 0,
    invalid_handle = 1,
    permission_denied = 2,
    out_of_memory = 3,
    invalid_argument = 4,
    resource_busy = 5,
    not_found = 6,
    already_exists = 7,
    timeout = 8,
    queue_full = 9,
    queue_empty = 10,
    would_block = 11,
    interrupted = 12,
    not_supported = 13,
    quota_exceeded = 14,
    generation_mismatch = 15,
    fault = 16,
    _max = 0xffff,
};

pub const SB0OpCode = enum(u16) {
    process_exit = 0x0000,
    process_info = 0x0001,
    process_spawn = 0x0002,
    fault_handler_set = 0x0010,

    memobj_create = 0x0100,
    memobj_map = 0x0101,
    memobj_unmap = 0x0102,
    memobj_info = 0x0103,
    memobj_resize = 0x0104,

    queue_create = 0x0200,
    queue_map = 0x0201,
    queue_submit = 0x0202,
    queue_wait = 0x0203,

    event_create = 0x0300,
    event_signal = 0x0301,
    event_reset = 0x0302,
    event_wait = 0x0303,
    fence_create = 0x0310,
    fence_signal = 0x0311,
    fence_wait = 0x0312,
    wait_multiple = 0x0320,

    thread_create = 0x0400,
    thread_exit = 0x0401,
    thread_join = 0x0402,
    thread_yield = 0x0403,
    thread_self = 0x0404,
    thread_set_priority = 0x0405,
    thread_sleep_until = 0x0406,

    handle_close = 0x0500,
    handle_duplicate = 0x0501,
    handle_info = 0x0502,
    handle_delegate = 0x0503,

    channel_create = 0x0600,
    channel_send = 0x0601,
    channel_receive = 0x0602,

    irq_bind = 0x0700,
    io_queue_create = 0x0710,

    time_now = 0x0800,
    time_sleep = 0x0801,
    timer_create = 0x0802,
    timer_wait = 0x0803,
    /// Revision 1. UTC wall clock: x0 = nanoseconds since the Unix epoch
    /// (1970-01-01T00:00:00Z, no leap seconds), x2 = WallClockSource. Status
    /// not_supported when the machine has no clock that knows the date.
    /// Not monotonic across a clock correction: use time_now for intervals.
    time_wall = 0x0804,

    /// Userspace personality thunk: x9=closure-locked operation ID, x0-x7
    /// retain the foreign function arguments. Only registered implementations
    /// may receive a thunk; the backend returns the foreign ABI result in x0.
    personality_invoke = 0x0900,

    /// Revision 1. Fill x0=buffer, x1=length (at most MAX_ENTROPY_FILL) with
    /// bytes from the kernel's CSPRNG. Returns x0 = bytes written (always
    /// the length on success). Never blocks; suitable for keys and nonces.
    entropy_fill = 0x0a00,

    debug_print = 0x0f00,
    debug_break = 0x0f01,
    debug_trace = 0x0f02,
    debug_perf_read = 0x0f03,
};

/// Largest entropy_fill request (bytes); larger requests are invalid_argument.
pub const MAX_ENTROPY_FILL: u64 = 64 * 1024;

/// time_wall's x2: where the kernel's wall clock comes from.
pub const WallClockSource = enum(u64) {
    /// The machine's battery-backed real-time clock (e.g. Arm PL031), read
    /// at second resolution and interpolated with the monotonic counter.
    rtc = 1,
    /// Time the kernel learned from the network.
    network = 2,
    /// The firmware's clock handed over by the boot loader.
    firmware = 3,
    _,
};
/// `debug_trace` selector 1 record. Arguments are x0=selector, x1=next
/// sequence (zero starts at the oldest retained event), x2=destination, and
/// x3=destination bytes. It returns x0=records copied and x2=next sequence;
/// x2's high bit reports a replay gap. Payload text, pixels, and PCM are never
/// included. Stage/modality/direction/status are stable numeric tags.
pub const DebugTraceRecordV1 = extern struct {
    sequence: u64,
    correlation_id: u64,
    timestamp_tick: u64,
    duration_ticks: u64,
    bytes: u64,
    work_units: u64,
    model_tag: u64,
    queue_depth: u16,
    stage: u8,
    direction: u8,
    status: u8,
    modality: u8,
    flags: u16,
};

pub const Feature = packed struct(u64) {
    display_queue: bool = false,
    input_queue: bool = false,
    audio_queue: bool = false,
    storage_queue: bool = false,
    frame_timestamps: bool = false,
    native_threads: bool = false,
    net_queue: bool = false,
    // ── Revision 1 ──
    /// The net_obj handle answers the TCP device operations (0x0060-0x0067).
    tcp_queue: bool = false,
    /// The storage handle answers DeviceIoOp.flush with a durable barrier.
    storage_flush: bool = false,
    /// SB0OpCode.entropy_fill is implemented.
    entropy: bool = false,
    /// SB0OpCode.time_wall is implemented.
    wall_clock: bool = false,
    // ── Revision 2 ──
    /// The net_obj handle answers DeviceIoOp.tcp_pair.
    tcp_pair: bool = false,
    _reserved: u52 = 0,
};

pub const FEATURE_TCP_QUEUE: u64 = @as(u64, 1) << 7;
pub const FEATURE_STORAGE_FLUSH: u64 = @as(u64, 1) << 8;
pub const FEATURE_ENTROPY: u64 = @as(u64, 1) << 9;
pub const FEATURE_WALL_CLOCK: u64 = @as(u64, 1) << 10;
pub const FEATURE_TCP_PAIR: u64 = @as(u64, 1) << 11;

pub const BootHandoffBlock = extern struct {
    magic: u32 = BHB_MAGIC,
    version: u16 = ABI_VERSION,
    flags: u16 = 0,
    process_id: u32 = 0,
    parent_id: u32 = 0,

    stack_base: u64 = 0,
    stack_size: u64 = 0,
    heap_base: u64 = 0,
    heap_size: u64 = 0,
    image_base: u64 = 0,
    image_size: u64 = 0,

    timer_freq_hz: u64 = 0,
    boot_timestamp_ticks: u64 = 0,

    initial_handle_count: u32 = 0,
    max_handle_count: u32 = MAX_HANDLES,

    tls_base: u64 = 0,
    tls_size: u64 = 0,
    feature_flags: u64 = 0,
    /// Revision 1: the ABI_REVISION the kernel implements (0 from a kernel
    /// older than this field, whose reserved bytes were zero).
    abi_revision: u16 = ABI_REVISION,
    _reserved0: [6]u8 = @splat(0),
    /// Revision 1: the app's arguments, a read-only block of NUL-terminated
    /// strings in order (the launcher's, e.g. APP.MFT `arg=` lines), at most
    /// MAX_ARGS_BYTES; it lives in the BHB page right after the BHB
    /// (BHB_ARGS_OFFSET). args_size 0: no arguments were given (use the
    /// image's defaults).
    args_base: u64 = 0,
    args_size: u64 = 0,

    _reserved: [120]u8 = @splat(0),
};

/// Revision 1: where the arguments block sits in the BHB page, and its cap.
pub const BHB_ARGS_OFFSET: u64 = 256;
pub const MAX_ARGS_BYTES: usize = PAGE_SIZE - BHB_ARGS_OFFSET;

pub const MemObjFlags = packed struct(u32) {
    readable: bool = true,
    writable: bool = false,
    executable: bool = false,
    shared: bool = false,
    device_memory: bool = false,
    contiguous: bool = false,
    _reserved: u26 = 0,
};

pub const MapFlags = packed struct(u32) {
    fixed_addr: bool = false,
    guard_below: bool = false,
    guard_above: bool = false,
    _reserved: u29 = 0,
};

/// Flat, pointer-free native thread creation contract. `entry` must resolve to
/// an executable mapping in the caller's process. A zero stack/TLS size asks
/// the kernel to use the image defaults.
pub const ThreadParams = extern struct {
    entry: u64 = 0,
    arg: u64 = 0,
    stack_size: u64 = 0,
    tls_size: u64 = 0,
    priority: u8 = 128,
    _reserved: [7]u8 = @splat(0),
};

pub const SchedulingClass = enum(u8) {
    realtime = 0,
    normal = 1,
    background = 2,
};

pub const ThreadPriority = extern struct {
    class: SchedulingClass = .normal,
    priority: u8 = 128,
    _reserved: [2]u8 = @splat(0),
};

pub const CpuMask = u64;

pub const SQE = extern struct {
    opcode: u16 = 0,
    flags: u16 = 0,
    handle: Handle = HANDLE_INVALID,
    user_data: u64 = 0,
    param: [5]u64 = @splat(0),
    _reserved: [8]u8 = @splat(0),
};

pub const CQE = extern struct {
    user_data: u64 = 0,
    result: i64 = 0,
    flags: u32 = 0,
    _reserved: u32 = 0,
};

pub const RingHeader = extern struct {
    head: u32 align(64) = 0,
    _pad_head: [60]u8 = @splat(0),
    tail: u32 align(64) = 0,
    _pad_tail: [60]u8 = @splat(0),
    mask: u32 = 0,
    depth: u32 = 0,
    flags: u32 = 0,
    _reserved: u32 = 0,
};

/// Queue-create contract: x0=depth, x1=flags (zero in v0), x2=device handle
/// or zero for a generic queue. queue_map returns x0=header and x2=entries.
pub const MAX_QUEUE_DEPTH: u32 = 64;
pub const QUEUE_ENTRIES_OFFSET: u64 = 0x100;

/// CQE.flags uses its low 16 bits for SB0Error and high 16 bits for
/// device-specific completion flags.
pub fn completionFlags(status: SB0Error, device_flags: u16) u32 {
    return @as(u32, @intFromEnum(status)) | (@as(u32, device_flags) << 16);
}

pub fn completionStatus(flags: u32) SB0Error {
    return @enumFromInt(@as(u16, @truncate(flags)));
}

pub const DisplayCompletion = packed struct(u16) {
    displayed: bool = false,
    replaced: bool = false,
    rejected: bool = false,
    _reserved: u13 = 0,
};

pub const DisplayMode = extern struct {
    width: u32 = 0,
    height: u32 = 0,
    pitch_bytes: u32 = 0,
    format: u32 = 0,
    refresh_millihz: u32 = 0,
    _reserved: [3]u32 = @splat(0),
};

/// A surface that a capture-capable client may read via DeviceIoOp.capture.
///
/// SB0 composites every app into a single scanout, so today enumeration
/// reports exactly one surface — the whole screen (`id` = 0). The struct is
/// forward-shaped for a future multi-surface compositor: `id` is an opaque
/// capture token and the geometry is in scanout pixels (top-left origin).
pub const CapturableSurface = extern struct {
    id: u64 = 0,
    x: i32 = 0,
    y: i32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    format: u32 = 0,
    /// Bitfield: 1 = whole-screen scanout. Higher bits reserved.
    flags: u32 = 0,
    _reserved: [2]u32 = @splat(0),
};

pub const InputQueueEvent = extern struct {
    timestamp_ticks: u64 = 0,
    sequence: u32 = 0,
    event_type: u16 = 0,
    code: u16 = 0,
    value: i32 = 0,
    _reserved: u32 = 0,
};

pub const InputState = extern struct {
    keys: [4]u64 = @splat(0),
    mouse_x: i32 = 0,
    mouse_y: i32 = 0,
    buttons: u32 = 0,
    dropped_events: u32 = 0,
};

pub const AudioFormat = extern struct {
    available: u32 = 0,
    sample_rate: u32 = 0,
    channels: u16 = 0,
    bits_per_sample: u16 = 0,
    ring_bytes: u32 = 0,
    underruns: u32 = 0,
    overruns: u32 = 0,
    _reserved: [2]u32 = @splat(0),
};

/// DeviceIoOp.metadata output. `block_count` blocks of `block_size` bytes are
/// the whole capability window: offsets are relative to it.
pub const StorageMetadata = extern struct {
    block_size: u32 = 512,
    read_only: u32 = 1,
    block_count: u64 = 0,
    max_transfer_bytes: u32 = 64 * 1024,
    /// Revision 1 (zero from older kernels).
    flags: StorageFlags = .{},
    _reserved: [2]u32 = @splat(0),
};

pub const StorageFlags = packed struct(u32) {
    /// DeviceIoOp.flush is implemented: a completed flush means every
    /// write_at completed before it is on stable media.
    flush: bool = false,
    /// The device has a volatile write cache: a completed write_at may be
    /// lost on power failure until a flush completes. False with `flush`
    /// set means writes are durable on completion (flush is still a barrier).
    volatile_cache: bool = false,
    /// The window's size came from the application's manifest request.
    sized_by_manifest: bool = false,
    _reserved: u29 = 0,
};

// ── TCP device (revision 1) ─────────────────────────────────────────────────
// TCP over IPv4 on the net_obj handle, for servers: passive open only. The
// kernel owns the TCP state machines, retransmission and windows; the process
// sees listeners and connections as opaque u32 ids (never zero, never reused
// while open). Every operation is non-blocking: one that cannot progress
// completes with would_block and the process waits with tcp_poll plus
// time_sleep / thread_yield. Only the `server` launch profile is granted it.

/// Readiness bits for TcpPollEntry.events / .revents (u16).
pub const TcpEvents = packed struct(u16) {
    /// Connection: bytes to read, or the peer finished (read returns fin).
    /// Listener: a connection waits in tcp_accept.
    readable: bool = false,
    /// Connection: tcp_write accepts at least one byte.
    writable: bool = false,
    /// Connection: the peer sent FIN (no more bytes after those queued).
    peer_closed: bool = false,
    /// The connection is gone (reset, timed out, or fully closed); revents
    /// only. Reading still returns queued bytes, then fin.
    hangup: bool = false,
    /// The id is not an open listener or connection of this process;
    /// revents only.
    invalid: bool = false,
    _reserved: u11 = 0,
};

/// One tcp_poll slot. The process fills `id` and `events`; the kernel writes
/// `revents` (always including hangup / invalid when they apply).
pub const TcpPollEntry = extern struct {
    id: u32 = 0,
    events: TcpEvents = .{},
    revents: TcpEvents = .{},
};

/// tcp_peer output: both ends of a connection (IPv4, network byte order in
/// `*_ip`, host order ports). For a listener the remote half is zero.
pub const TcpEndpoints = extern struct {
    local_ip: [4]u8 = @splat(0),
    remote_ip: [4]u8 = @splat(0),
    local_port: u16 = 0,
    remote_port: u16 = 0,
    _reserved: u32 = 0,
};

/// Flags in the high 16 bits of CQE.flags for tcp_read / tcp_write.
pub const TcpFlags = packed struct(u16) {
    /// tcp_read: the peer finished and every byte was read (result 0).
    fin: bool = false,
    /// The connection was reset or timed out (status also not success
    /// for a write).
    reset: bool = false,
    _reserved: u14 = 0,
};

/// tcp_close param[1] bits.
pub const TcpCloseFlags = packed struct(u64) {
    /// Send RST and drop queued bytes instead of an orderly FIN.
    abort: bool = false,
    _reserved: u63 = 0,
};

/// tcp_shutdown param[1].
pub const TcpShutdown = enum(u64) {
    /// Stop sending: FIN after queued bytes; reading continues.
    write = 1,
};

/// Largest backlog tcp_listen honours (pending, not yet accepted).
pub const TCP_MAX_BACKLOG: u64 = 64;
/// Largest tcp_poll array.
pub const TCP_MAX_POLL: u64 = 256;
/// Bytes one end of a tcp_pair holds unread (at least this many; a write
/// beyond what is free accepts part, then would_block).
pub const TCP_PAIR_BUFFER: u64 = 256;

// ── Network Device Structures ────────────────────────────────────────────────
// These are written into EL0-mapped buffers by the kernel net_device processor.

/// Event types reported by net_poll.
pub const NetEventType = enum(u8) {
    /// A new QUIC connection completed handshake and is ready.
    connection_ready = 0,
    /// A stream has data available for reading.
    stream_readable = 1,
    /// A stream's send buffer has space (was previously full).
    stream_writable = 2,
    /// A stream received FIN from the peer.
    stream_finished = 3,
    /// A stream was reset by the peer.
    stream_reset = 4,
    /// A connection was closed (idle timeout, peer close, or error).
    connection_closed = 5,
    /// The listener accepted a new connection (connection_id in event.id).
    connection_accepted = 6,
};

/// A single network event, written into the EL0 poll buffer.
/// Compact: 16 bytes, cache-line friendly for batch reads.
pub const NetEvent = extern struct {
    event_type: NetEventType = .connection_ready,
    _pad: [3]u8 = @splat(0),
    connection_id: u32 = 0,
    stream_id: u64 = 0,
};

/// Flags in the high 16 bits of CQE.flags for net_stream_read completions.
pub const NetStreamFlags = packed struct(u16) {
    /// The peer sent FIN — no more data on this stream.
    fin: bool = false,
    /// The peer reset this stream (error_code in CQE.result).
    reset: bool = false,
    /// More data is available beyond what was read (buffer was full).
    has_more: bool = false,
    _reserved: u13 = 0,
};

/// Flags in the high 16 bits of CQE.flags for net_accept completions.
pub const NetAcceptFlags = packed struct(u16) {
    /// The connection negotiated a known ALPN (e.g. "h3").
    has_alpn: bool = false,
    /// 0-RTT data was accepted on this connection.
    zero_rtt: bool = false,
    _reserved: u14 = 0,
};

/// Write flags (param[4] of net_stream_write).
pub const NetWriteFlags = packed struct(u64) {
    /// Send FIN after this write (half-close the send side).
    fin: bool = false,
    _reserved: u63 = 0,
};

/// Connection/listener statistics, written into EL0 buffer by net_stats.
pub const NetStats = extern struct {
    /// Total connections accepted since bind.
    total_accepted: u64 = 0,
    /// Currently active connections.
    active_connections: u32 = 0,
    /// Total streams opened across all connections.
    total_streams: u32 = 0,
    /// Total bytes received (application data).
    bytes_received: u64 = 0,
    /// Total bytes sent (application data).
    bytes_sent: u64 = 0,
    /// Total handshake failures.
    handshake_failures: u32 = 0,
    /// Total idle timeouts.
    idle_timeouts: u32 = 0,
    _reserved: [24]u8 = @splat(0),
};

/// Feature flag for the BHB indicating net_obj queue support.
pub const FEATURE_NET_QUEUE: u64 = @as(u64, 1) << 6;

pub const FrameStatistics = extern struct {
    submitted: u64 = 0,
    displayed: u64 = 0,
    replaced: u64 = 0,
    rejected: u64 = 0,
    duplicate: u64 = 0,
    late: u64 = 0,
    last_frame_id: u64 = 0,
    last_present_ticks: u64 = 0,
};

pub const DeviceIoOp = enum(u16) {
    // ── Display (0x0000–0x001F) ──
    query = 0x0000,
    read_events = 0x0001,
    query_state = 0x0002,

    /// Inject a synthetic pointer event into the input pipeline. Requires the
    /// input handle to carry the write capability. Feeds the same event queue
    /// and pointer state that read_events / query_state observe.
    /// param[0] = kind (0 = left-button click at (x,y): move + down + up)
    /// param[1] = x in scanout pixels
    /// param[2] = y in scanout pixels
    inject_pointer = 0x0003,

    acquire_surface = 0x0010,
    present = 0x0011,
    set_mode = 0x0012,

    /// Capture a capturable surface's pixels into a caller buffer. Requires the
    /// display handle to carry the read capability. Pixels are BGRX8888, packed
    /// at `width*4` stride, top-left origin — the same format present() accepts.
    /// param[0] = surface id (from the query selector 2 enumeration; 0 = screen)
    /// param[1] = destination buffer address (EL0-mapped, writable)
    /// param[2] = destination capacity in bytes (must be >= width*height*4)
    /// CQE result = bytes written on success
    capture = 0x0013,

    // ── Audio (0x0020–0x002F) ──
    submit_pcm = 0x0020,
    drain_audio = 0x0021,

    // ── Storage (0x0030–0x003F) ──
    read_at = 0x0030,
    metadata = 0x0031,
    /// Write aligned bytes inside the delegated storage capability window.
    /// param[0] = capability-relative byte offset
    /// param[1] = source buffer address
    /// param[2] = byte length (512-byte aligned, maximum 64 KiB)
    write_at = 0x0032,
    /// Revision 1. Durable barrier: completes once every write_at that
    /// completed before it is on stable media (virtio-blk FLUSH). No params.
    /// not_supported when StorageMetadata.flags.flush is clear.
    flush = 0x0033,

    // ── Network (0x0040–0x005F) ──
    // QUIC server exposed to EL0 via queue-bound net_obj handle.
    // The kernel manages QUIC connections, TLS, and transport at EL1;
    // EL0 sees only stream-level read/write operations.

    /// Bind a UDP port for incoming QUIC connections.
    /// param[0] = port (u16 in low bits, 0 = kernel-assigned)
    /// param[1] = max_connections (u16, capped at kernel limit)
    /// CQE result = assigned port on success
    net_bind = 0x0040,

    /// Accept the next pending QUIC connection.
    /// Non-blocking: returns would_block if no connection pending.
    /// CQE result = connection_id (u32) identifying this connection
    /// CQE flags high = NetAcceptFlags (has_alpn, etc.)
    net_accept = 0x0041,

    /// Read data from a QUIC stream (request body or client data).
    /// param[0] = connection_id
    /// param[1] = stream_id (client bidi: 0, 4, 8, ...)
    /// param[2] = dest_buffer_addr (in EL0 mapped memory)
    /// param[3] = max_bytes
    /// CQE result = bytes_read (0 if no data available yet)
    /// CQE flags high = NetStreamFlags (fin, reset, etc.)
    net_stream_read = 0x0042,

    /// Write data to a QUIC stream (response headers + body).
    /// param[0] = connection_id
    /// param[1] = stream_id
    /// param[2] = src_buffer_addr
    /// param[3] = length
    /// param[4] = flags (bit 0 = FIN: close stream after write)
    /// CQE result = bytes_written
    net_stream_write = 0x0043,

    /// Close a QUIC stream (half-close send side).
    /// param[0] = connection_id
    /// param[1] = stream_id
    /// param[2] = error_code (0 = clean close, >0 = RESET_STREAM)
    net_stream_close = 0x0044,

    /// Close an entire QUIC connection (sends CONNECTION_CLOSE).
    /// param[0] = connection_id
    /// param[1] = error_code (0 = no_error)
    net_conn_close = 0x0045,

    /// Poll for network events (non-blocking).
    /// param[0] = events_buffer_addr (array of NetEvent in EL0 memory)
    /// param[1] = max_events
    /// CQE result = number of events written
    net_poll = 0x0046,

    /// Query connection/listener statistics.
    /// param[0] = connection_id (0 = listener stats)
    /// param[1] = dest_buffer_addr (NetStats struct in EL0 memory)
    /// CQE result = 0 on success
    net_stats = 0x0047,

    // ── TCP (0x0060–0x006F), revision 1 ──
    // On the net_obj handle; Feature.tcp_queue says the kernel has them.

    /// Listen on a TCP port. Several listeners per process.
    /// param[0] = port (1-65535)
    /// param[1] = backlog (0 = kernel default, capped at TCP_MAX_BACKLOG)
    /// param[2] = local IPv4 as u32, network order in the low 4 bytes as
    ///            [a,b,c,d] = a | b<<8 | c<<16 | d<<24 (0 = any address)
    /// CQE result = listener id. already_exists: the port is taken;
    /// quota_exceeded: no TCP slot left.
    tcp_listen = 0x0060,

    /// Take the next established (or establishing) connection of a listener.
    /// param[0] = listener id
    /// param[1] = optional TcpEndpoints output address (0 = none)
    /// CQE result = connection id; would_block when none is pending.
    tcp_accept = 0x0061,

    /// Read received bytes.
    /// param[0] = connection id, param[1] = destination, param[2] = capacity
    /// CQE result = bytes read (> 0); 0 with TcpFlags.fin when the peer
    /// finished and nothing is left; would_block when nothing yet.
    tcp_read = 0x0062,

    /// Queue bytes to send; partial writes are normal.
    /// param[0] = connection id, param[1] = source, param[2] = length
    /// CQE result = bytes accepted (> 0); would_block when the send buffer
    /// is full; invalid_argument after shutdown; not_found (with
    /// TcpFlags.reset) when the connection is gone.
    tcp_write = 0x0063,

    /// Half-close. param[0] = connection id, param[1] = TcpShutdown.
    tcp_shutdown = 0x0064,

    /// Close a connection or listener and release its id.
    /// param[0] = id, param[1] = TcpCloseFlags. Queued bytes are still sent
    /// unless abort. Closing a listener refuses its not-yet-accepted
    /// connections.
    tcp_close = 0x0065,

    /// Readiness of several listeners/connections at once (non-blocking).
    /// param[0] = TcpPollEntry array address, param[1] = entry count
    /// (at most TCP_MAX_POLL). CQE result = entries with nonzero revents.
    tcp_poll = 0x0066,

    /// Both endpoints of a connection (or a listener's local one).
    /// param[0] = id, param[1] = TcpEndpoints output address.
    tcp_peer = 0x0067,

    /// Revision 2 (Feature.tcp_pair): a connected pair of connections that
    /// never leave the process, the socketpair of this ABI: bytes written
    /// to one are read from the other, in order. Both ids take tcp_read,
    /// tcp_write, tcp_shutdown, tcp_close, tcp_poll and tcp_peer like
    /// accepted connections (closing one end is the other's FIN; tcp_peer
    /// reports 127.0.0.1 with port 0 on both halves). Each end buffers at
    /// least TCP_PAIR_BUFFER unread bytes. The pair counts as two sockets
    /// of the process's TCP quota.
    /// param[0] = address of a [2]u32 that receives the two ids
    /// CQE result = 0; quota_exceeded: fewer than two TCP slots left.
    tcp_pair = 0x0068,
};

pub const SB0XHeader = extern struct {
    magic: [4]u8 = SB0X_MAGIC,
    version: u8 = SB0X_FORMAT_VERSION,
    flags: u8 = 0,
    abi_version: u16 = SB0X_ABI_VERSION,
    entry_offset: u64 = 0,
    segment_count: u16 = 0,
    _reserved_hdr: u16 = 0,
    tls_template_offset: u32 = 0,
    tls_template_size: u32 = 0,
    tls_bss_size: u32 = 0,
    image_size: u64 = 0,
    stack_size: u64 = 0,
    _reserved: [16]u8 = @splat(0),
};

pub const SB0XSegment = extern struct {
    file_offset: u64 = 0,
    vaddr_offset: u64 = 0,
    file_size: u64 = 0,
    mem_size: u64 = 0,
    flags: SegmentFlags = .{},
    _pad: [4]u8 = @splat(0),

    pub const SegmentFlags = packed struct(u32) {
        readable: bool = true,
        writable: bool = false,
        executable: bool = false,
        _reserved: u29 = 0,
    };
};

pub const TrapResult = extern struct {
    value: u64 = 0,
    status: SB0Error = .success,
    extra: u64 = 0,
};

comptime {
    if (@sizeOf(HandleCaps) != 2) @compileError("HandleCaps must be 2 bytes");
    if (@sizeOf(HandleEntry) != 12) @compileError("HandleEntry must be 12 bytes");
    if (@sizeOf(HandleTable) > PAGE_SIZE) @compileError("HandleTable must fit in one page");
    if (@sizeOf(BootHandoffBlock) != 256) @compileError("BHB must be 256 bytes");
    if (@sizeOf(SQE) != 64) @compileError("SQE must be 64 bytes");
    if (@sizeOf(CQE) != 24) @compileError("CQE must be 24 bytes");
    if (@sizeOf(ThreadParams) != 40) @compileError("ThreadParams must be 40 bytes");
    if (@sizeOf(ThreadPriority) != 4) @compileError("ThreadPriority must be 4 bytes");
    if (@sizeOf(RingHeader) > QUEUE_ENTRIES_OFFSET) @compileError("RingHeader exceeds queue metadata area");
    if (@sizeOf(DisplayMode) != 32) @compileError("DisplayMode must be 32 bytes");
    if (@sizeOf(InputQueueEvent) != 24) @compileError("InputQueueEvent must be 24 bytes");
    if (@sizeOf(InputState) != 48) @compileError("InputState must be 48 bytes");
    if (@sizeOf(AudioFormat) != 32) @compileError("AudioFormat must be 32 bytes");
    if (@sizeOf(StorageMetadata) != 32) @compileError("StorageMetadata must be 32 bytes");
    if (@sizeOf(NetEvent) != 16) @compileError("NetEvent must be 16 bytes");
    if (@sizeOf(NetStats) != 64) @compileError("NetStats must be 64 bytes");
    if (@sizeOf(FrameStatistics) != 64) @compileError("FrameStatistics must be 64 bytes");
    if (@sizeOf(DebugTraceRecordV1) != DEBUG_TRACE_RECORD_BYTES)
        @compileError("DebugTraceRecordV1 must be 64 bytes");
    if (@sizeOf(SB0XHeader) != 64) @compileError("SB0X header must be 64 bytes");
    if (@sizeOf(SB0XSegment) != 40) @compileError("SB0X segment must be 40 bytes");
    if (@offsetOf(BootHandoffBlock, "abi_revision") != 112) @compileError("BHB abi_revision must follow feature_flags");
    if (@offsetOf(BootHandoffBlock, "args_base") != 120) @compileError("BHB args_base must be at 120");
    if (@offsetOf(BootHandoffBlock, "args_size") != 128) @compileError("BHB args_size must be at 128");
    if (@sizeOf(TcpPollEntry) != 8) @compileError("TcpPollEntry must be 8 bytes");
    if (@sizeOf(TcpEndpoints) != 16) @compileError("TcpEndpoints must be 16 bytes");
    if (@offsetOf(StorageMetadata, "flags") != 20) @compileError("StorageMetadata.flags must replace the first reserved word");
}

const testing = @import("std").testing;

test "consolidated SB0 layouts" {
    try testing.expectEqual(@as(usize, 256), @sizeOf(BootHandoffBlock));
    try testing.expectEqual(@as(usize, 64), @sizeOf(SB0XHeader));
    try testing.expectEqual(@as(usize, 40), @sizeOf(SB0XSegment));
    try testing.expectEqual(@as(usize, 64), @sizeOf(SQE));
    try testing.expectEqual(@as(usize, 24), @sizeOf(CQE));
}

test "classic opcodes remain stable" {
    try testing.expectEqual(@as(u16, 0x0000), @intFromEnum(SB0OpCode.process_exit));
    try testing.expectEqual(@as(u16, 0x0202), @intFromEnum(SB0OpCode.queue_submit));
    try testing.expectEqual(@as(u16, 0x0800), @intFromEnum(SB0OpCode.time_now));
    try testing.expectEqual(@as(u16, 0x0f00), @intFromEnum(SB0OpCode.debug_print));
}

test "Nevo device features stay in reserved feature bits" {
    const features = Feature{
        .display_queue = true,
        .input_queue = true,
        .audio_queue = true,
        .frame_timestamps = true,
    };
    const bits: u64 = @bitCast(features);
    try testing.expectEqual(@as(u64, 0b1_0111), bits);
}

test "revision 1 opcodes, device operations and feature bits" {
    try testing.expect(ABI_REVISION >= 1);
    try testing.expectEqual(@as(u16, 0x0804), @intFromEnum(SB0OpCode.time_wall));
    try testing.expectEqual(@as(u16, 0x0a00), @intFromEnum(SB0OpCode.entropy_fill));
    try testing.expectEqual(@as(u16, 0x0033), @intFromEnum(DeviceIoOp.flush));
    try testing.expectEqual(@as(u16, 0x0060), @intFromEnum(DeviceIoOp.tcp_listen));
    try testing.expectEqual(@as(u16, 0x0061), @intFromEnum(DeviceIoOp.tcp_accept));
    try testing.expectEqual(@as(u16, 0x0062), @intFromEnum(DeviceIoOp.tcp_read));
    try testing.expectEqual(@as(u16, 0x0063), @intFromEnum(DeviceIoOp.tcp_write));
    try testing.expectEqual(@as(u16, 0x0064), @intFromEnum(DeviceIoOp.tcp_shutdown));
    try testing.expectEqual(@as(u16, 0x0065), @intFromEnum(DeviceIoOp.tcp_close));
    try testing.expectEqual(@as(u16, 0x0066), @intFromEnum(DeviceIoOp.tcp_poll));
    try testing.expectEqual(@as(u16, 0x0067), @intFromEnum(DeviceIoOp.tcp_peer));
    const features = Feature{ .tcp_queue = true, .storage_flush = true, .entropy = true, .wall_clock = true };
    const bits: u64 = @bitCast(features);
    try testing.expectEqual(FEATURE_TCP_QUEUE | FEATURE_STORAGE_FLUSH | FEATURE_ENTROPY | FEATURE_WALL_CLOCK, bits);
    try testing.expectEqual(@as(u64, 0x780), bits);
    const net: u64 = @bitCast(Feature{ .net_queue = true });
    try testing.expectEqual(FEATURE_NET_QUEUE, net);
}

test "revision 2: tcp_pair" {
    try testing.expectEqual(@as(u16, 2), ABI_REVISION);
    try testing.expectEqual(@as(u16, 0x0068), @intFromEnum(DeviceIoOp.tcp_pair));
    const bits: u64 = @bitCast(Feature{ .tcp_pair = true });
    try testing.expectEqual(FEATURE_TCP_PAIR, bits);
    try testing.expectEqual(@as(u64, 0x800), bits);
}

test "a revision 0 kernel's zeroed reserved bytes read as revision 0" {
    var bhb = BootHandoffBlock{};
    try testing.expectEqual(ABI_REVISION, bhb.abi_revision);
    const bytes: *[256]u8 = @ptrCast(&bhb);
    @memset(bytes[112..], 0);
    try testing.expectEqual(@as(u16, 0), bhb.abi_revision);
    try testing.expectEqual(@as(u64, 0), bhb.args_size);
    const meta = StorageMetadata{};
    const flags: u32 = @bitCast(meta.flags);
    try testing.expectEqual(@as(u32, 0), flags);
}
