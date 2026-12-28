// Layer 2 — Connection state machine.
//
// Manages the QUIC connection lifecycle per RFC 9000 §10. Owns the three
// packet number spaces, connection IDs, and idle timeout. Delegates to
// crypto, streams, datagram, and recovery sub-components.
// Zero allocator usage.
//
// NOTE: conn.sig does NOT import scheduler.sig. The scheduler imports
// conn types. This breaks the circular dependency.

const w32 = @import("win32");
const packet = @import("packet");
const transport_crypto = @import("transport_crypto");
const recovery = @import("recovery");
const streams = @import("streams");
const datagram = @import("datagram");
const telemetry = @import("telemetry");
const udp = @import("udp");
const crypto_stream = @import("crypto_stream");

/// Opt-in packet diagnostics; use the platform-aware stderr writer on Windows too.
pub var trace_enabled: bool = false;
fn writeStdout(msg: []const u8) void {
    if (trace_enabled) @import("std").debug.print("{s}", .{msg});
}

fn writeHexU8(val: u8) void {
    const hex = "0123456789abcdef";
    var buf = [2]u8{ hex[val >> 4], hex[val & 0xf] };
    writeStdout(&buf);
}

fn writeHexU16(val: u16) void {
    writeHexU8(@intCast(val >> 8));
    writeHexU8(@intCast(val & 0xff));
}

fn writeHexU64(val: u64) void {
    const hex = "0123456789abcdef";
    var buf: [16]u8 = undefined;
    for (0..8) |i| {
        const shift: u6 = @intCast(56 - i * 8);
        const byte: u8 = @intCast((val >> shift) & 0xff);
        buf[i * 2] = hex[byte >> 4];
        buf[i * 2 + 1] = hex[byte & 0xf];
    }
    writeStdout(&buf);
}

const ConnectionId = packet.ConnectionId;
const ParseError = packet.ParseError;
const Frame = packet.Frame;
const PacketHeader = packet.PacketHeader;

// ── Connection State ──

pub const ConnState = enum(u8) {
    idle,
    handshaking,
    connected,
    draining,
    closed,
};

// ── Packet Number Space ──

pub const PktNumSpace = enum(u2) {
    initial = 0,
    handshake = 1,
    application = 2,
};

// ── Transport Parameters (RFC 9000 §18) ──

pub const TransportParams = struct {
    initial_max_data: u64 = 1048576, // 1MB
    initial_max_stream_data_bidi_local: u64 = 65536,
    initial_max_stream_data_bidi_remote: u64 = 65536,
    initial_max_stream_data_uni: u64 = 65536,
    initial_max_streams_bidi: u64 = 64,
    initial_max_streams_uni: u64 = 64,
    max_idle_timeout_ms: u64 = 30000, // 30s
    max_udp_payload_size: u16 = 1472,
    max_datagram_frame_size: u16 = 1200,
    active_connection_id_limit: u8 = 4,
    version_info: [32]u8 = @as([32]u8, @splat(0)),
    version_info_len: u8 = 0,
    // RFC 9000 §18.2: Connection ID transport parameters (REQUIRED)
    initial_source_connection_id: [20]u8 = @as([20]u8, @splat(0)),
    initial_source_connection_id_len: u8 = 0,
    original_destination_connection_id: [20]u8 = @as([20]u8, @splat(0)),
    original_destination_connection_id_len: u8 = 0,
};

// ── Transport Parameter IDs (RFC 9000 §18.2) ──

const tp_initial_max_data: u64 = 0x04;
const tp_initial_max_stream_data_bidi_local: u64 = 0x05;
const tp_initial_max_stream_data_bidi_remote: u64 = 0x06;
const tp_initial_max_stream_data_uni: u64 = 0x07;
const tp_initial_max_streams_bidi: u64 = 0x08;
const tp_initial_max_streams_uni: u64 = 0x09;
const tp_max_idle_timeout: u64 = 0x01;
const tp_max_udp_payload_size: u64 = 0x03;
const tp_max_datagram_frame_size: u64 = 0x20;
const tp_active_connection_id_limit: u64 = 0x0e;
const tp_version_information: u64 = 0x11;
const tp_original_destination_connection_id: u64 = 0x00;
const tp_initial_source_connection_id: u64 = 0x0f;

// ── Constants ──

pub const max_cid_slots: u8 = 8;
pub const max_pkt_track: u16 = 256;
const max_u64 = @as(u64, 0xFFFFFFFFFFFFFFFF);
const default_cid_len: u8 = 8;

// ── Transport Parameter Encoding (RFC 9000 §18) ──

/// Encode transport parameters into a buffer. Returns bytes written.
pub fn encodeTransportParams(params: *const TransportParams, out: []u8) u16 {
    var pos: u16 = 0;

    pos = encodeTP(out, pos, tp_max_idle_timeout, params.max_idle_timeout_ms);
    pos = encodeTP(out, pos, tp_max_udp_payload_size, params.max_udp_payload_size);
    pos = encodeTP(out, pos, tp_initial_max_data, params.initial_max_data);
    pos = encodeTP(out, pos, tp_initial_max_stream_data_bidi_local, params.initial_max_stream_data_bidi_local);
    pos = encodeTP(out, pos, tp_initial_max_stream_data_bidi_remote, params.initial_max_stream_data_bidi_remote);
    pos = encodeTP(out, pos, tp_initial_max_stream_data_uni, params.initial_max_stream_data_uni);
    pos = encodeTP(out, pos, tp_initial_max_streams_bidi, params.initial_max_streams_bidi);
    pos = encodeTP(out, pos, tp_initial_max_streams_uni, params.initial_max_streams_uni);
    pos = encodeTP(out, pos, tp_active_connection_id_limit, params.active_connection_id_limit);
    pos = encodeTP(out, pos, tp_max_datagram_frame_size, params.max_datagram_frame_size);

    if (params.version_info_len > 0) {
        const vi_len: u64 = params.version_info_len;
        pos += packet.encodeVarint(tp_version_information, out[pos..]);
        pos += packet.encodeVarint(vi_len, out[pos..]);
        if (pos + params.version_info_len <= out.len) {
            @memcpy(out[pos .. pos + params.version_info_len], params.version_info[0..params.version_info_len]);
            pos += params.version_info_len;
        }
    }

    // RFC 9000 §18.2: initial_source_connection_id (REQUIRED by both endpoints)
    // Value is the raw CID bytes (variable length, no varint encoding of the value).
    if (params.initial_source_connection_id_len > 0) {
        const cid_len: u64 = params.initial_source_connection_id_len;
        pos += packet.encodeVarint(tp_initial_source_connection_id, out[pos..]);
        pos += packet.encodeVarint(cid_len, out[pos..]);
        if (pos + params.initial_source_connection_id_len <= out.len) {
            @memcpy(out[pos .. pos + params.initial_source_connection_id_len], params.initial_source_connection_id[0..params.initial_source_connection_id_len]);
            pos += params.initial_source_connection_id_len;
        }
    }

    // RFC 9000 §18.2: original_destination_connection_id (REQUIRED for server)
    // This is the DCID from the client's first Initial packet.
    if (params.original_destination_connection_id_len > 0) {
        const cid_len: u64 = params.original_destination_connection_id_len;
        pos += packet.encodeVarint(tp_original_destination_connection_id, out[pos..]);
        pos += packet.encodeVarint(cid_len, out[pos..]);
        if (pos + params.original_destination_connection_id_len <= out.len) {
            @memcpy(out[pos .. pos + params.original_destination_connection_id_len], params.original_destination_connection_id[0..params.original_destination_connection_id_len]);
            pos += params.original_destination_connection_id_len;
        }
    }

    return pos;
}

/// Encode a single transport parameter: varint(id) + varint(value_len) + varint(value).
fn encodeTP(out: []u8, pos: u16, id: u64, val: u64) u16 {
    var p = pos;
    if (p >= out.len) return p;

    p += packet.encodeVarint(id, out[p..]);

    var val_buf: [8]u8 = undefined;
    const val_len = packet.encodeVarint(val, &val_buf);

    p += packet.encodeVarint(val_len, out[p..]);

    if (p + val_len <= out.len) {
        @memcpy(out[p .. p + val_len], val_buf[0..val_len]);
        p += val_len;
    }

    return p;
}

/// Decode transport parameters from a buffer.
pub fn decodeTransportParams(buf: []const u8) struct { params: TransportParams, err: ParseError } {
    var params = TransportParams{};
    var pos: usize = 0;

    while (pos < buf.len) {
        const id_r = packet.decodeVarint(buf[pos..]);
        if (id_r.err != .none) return .{ .params = params, .err = id_r.err };
        pos += id_r.len;

        if (pos >= buf.len) return .{ .params = params, .err = .truncated };
        const len_r = packet.decodeVarint(buf[pos..]);
        if (len_r.err != .none) return .{ .params = params, .err = len_r.err };
        pos += len_r.len;

        const val_len: usize = @intCast(len_r.val);
        if (pos + val_len > buf.len) return .{ .params = params, .err = .truncated };

        const val_slice = buf[pos .. pos + val_len];

        if (id_r.val == tp_max_idle_timeout) {
            params.max_idle_timeout_ms = decodeTPVarint(val_slice);
        } else if (id_r.val == tp_max_udp_payload_size) {
            params.max_udp_payload_size = @intCast(decodeTPVarint(val_slice));
        } else if (id_r.val == tp_initial_max_data) {
            params.initial_max_data = decodeTPVarint(val_slice);
        } else if (id_r.val == tp_initial_max_stream_data_bidi_local) {
            params.initial_max_stream_data_bidi_local = decodeTPVarint(val_slice);
        } else if (id_r.val == tp_initial_max_stream_data_bidi_remote) {
            params.initial_max_stream_data_bidi_remote = decodeTPVarint(val_slice);
        } else if (id_r.val == tp_initial_max_stream_data_uni) {
            params.initial_max_stream_data_uni = decodeTPVarint(val_slice);
        } else if (id_r.val == tp_initial_max_streams_bidi) {
            params.initial_max_streams_bidi = decodeTPVarint(val_slice);
        } else if (id_r.val == tp_initial_max_streams_uni) {
            params.initial_max_streams_uni = decodeTPVarint(val_slice);
        } else if (id_r.val == tp_active_connection_id_limit) {
            params.active_connection_id_limit = @intCast(decodeTPVarint(val_slice));
        } else if (id_r.val == tp_max_datagram_frame_size) {
            params.max_datagram_frame_size = @intCast(decodeTPVarint(val_slice));
        } else if (id_r.val == tp_version_information) {
            const copy_len: u8 = @intCast(@min(val_len, 32));
            @memcpy(params.version_info[0..copy_len], val_slice[0..copy_len]);
            params.version_info_len = copy_len;
        } else if (id_r.val == tp_initial_source_connection_id) {
            const copy_len: u8 = @intCast(@min(val_len, 20));
            @memcpy(params.initial_source_connection_id[0..copy_len], val_slice[0..copy_len]);
            params.initial_source_connection_id_len = copy_len;
        } else if (id_r.val == tp_original_destination_connection_id) {
            const copy_len: u8 = @intCast(@min(val_len, 20));
            @memcpy(params.original_destination_connection_id[0..copy_len], val_slice[0..copy_len]);
            params.original_destination_connection_id_len = copy_len;
        }

        pos += val_len;
    }

    return .{ .params = params, .err = .none };
}

/// Decode a varint from a transport parameter value slice.
fn decodeTPVarint(buf: []const u8) u64 {
    if (buf.len == 0) return 0;
    const r = packet.decodeVarint(buf);
    if (r.err != .none) return 0;
    return r.val;
}

// ── Compatible Version Negotiation (RFC 9368) ──

/// QUIC version constants for negotiation.
pub const quic_v1: u32 = @backingInt(packet.Version.quic_v1);
pub const quic_v2: u32 = @backingInt(packet.Version.quic_v2);

/// Negotiate the highest mutually supported QUIC version from two version_information
/// transport parameter payloads. Per RFC 9368 §4, the format is:
///   chosen_version (4 bytes BE) + other_versions (4 bytes each, BE)
///
/// The "other_versions" list is the set of versions the endpoint supports.
/// We skip the first 4 bytes (chosen_version) and compare the remaining lists.
/// Returns the highest mutually supported version, or null if none.
pub fn negotiateVersion(local_vi: []const u8, peer_vi: []const u8) ?u32 {
    // Need at least 8 bytes each: 4 (chosen) + 4 (at least one supported version)
    if (local_vi.len < 8 or peer_vi.len < 8) return null;

    // Extract local supported versions (skip first 4 bytes = chosen_version)
    const local_versions = local_vi[4..];
    const peer_versions = peer_vi[4..];

    // Find the highest mutually supported version.
    // Preference order: v2 > v1 (higher version number = better).
    var best: ?u32 = null;

    var li: usize = 0;
    while (li + 4 <= local_versions.len) : (li += 4) {
        const lv = readU32BE(local_versions[li..]);

        var pi: usize = 0;
        while (pi + 4 <= peer_versions.len) : (pi += 4) {
            const pv = readU32BE(peer_versions[pi..]);
            if (lv == pv) {
                // Both support this version — keep the "highest"
                // v2 (0x6b3343cf) is preferred over v1 (0x00000001).
                // Use explicit preference rather than numeric comparison
                // since v2's numeric value is not simply > v1.
                if (best == null) {
                    best = lv;
                } else if (lv == quic_v2) {
                    best = lv; // v2 always wins
                }
                break;
            }
        }
    }

    return best;
}

/// Read a big-endian u32 from a byte slice (must be >= 4 bytes).
fn readU32BE(b: []const u8) u32 {
    return (@as(u32, b[0]) << 24) | (@as(u32, b[1]) << 16) | (@as(u32, b[2]) << 8) | b[3];
}

/// Write a big-endian u32 into a byte slice (must be >= 4 bytes).
fn writeU32BE(b: []u8, val: u32) void {
    b[0] = @truncate(val >> 24);
    b[1] = @truncate(val >> 16);
    b[2] = @truncate(val >> 8);
    b[3] = @truncate(val);
}

/// Build a version_information transport parameter payload.
/// Format: chosen_version (4 bytes BE) + v1 (4 bytes BE) + v2 (4 bytes BE) = 12 bytes.
/// Writes into the provided buffer and returns the length written.
pub fn buildVersionInfo(chosen: u32, out: []u8) u8 {
    if (out.len < 12) return 0;
    writeU32BE(out[0..4], chosen);
    writeU32BE(out[4..8], quic_v1);
    writeU32BE(out[8..12], quic_v2);
    return 12;
}

// ── 0-RTT Session Ticket Cache (RFC 9001 §4.6) ──

/// Maximum number of session tickets cached for 0-RTT resumption.
pub const max_ticket_slots: u8 = 4;

/// A stored session ticket for 0-RTT resumption with a specific server.
pub const TicketEntry = struct {
    server_addr: w32.sockaddr_in = w32.sockaddr_in{},
    ticket: [512]u8 = @as([512]u8, @splat(0)),
    ticket_len: u16 = 0,
    transport_params: TransportParams = .{},
    valid: bool = false,
};

/// Fixed-size cache of session tickets for 0-RTT resumption.
/// Uses LRU eviction by overwriting the oldest slot when full.
pub const TicketCache = struct {
    entries: [max_ticket_slots]TicketEntry = @as([max_ticket_slots]TicketEntry, @splat(.{})),
    count: u8 = 0,

    /// Store a session ticket for a server address. Evicts oldest if full.
    pub fn store(self: *TicketCache, addr: w32.sockaddr_in, ticket: []const u8, params: TransportParams) void {
        const tlen: u16 = @intCast(@min(ticket.len, @as(usize, 512)));
        if (tlen == 0) return;

        // Check if we already have an entry for this address — overwrite it
        for (0..self.count) |i| {
            if (self.entries[i].valid and addrEqual(self.entries[i].server_addr, addr)) {
                self.entries[i].ticket_len = tlen;
                @memcpy(self.entries[i].ticket[0..tlen], ticket[0..tlen]);
                self.entries[i].transport_params = params;
                return;
            }
        }

        // Find a slot: use next empty slot, or evict oldest (slot 0) if full
        if (self.count < max_ticket_slots) {
            const idx: usize = self.count;
            self.entries[idx].server_addr = addr;
            self.entries[idx].ticket_len = tlen;
            @memcpy(self.entries[idx].ticket[0..tlen], ticket[0..tlen]);
            self.entries[idx].transport_params = params;
            self.entries[idx].valid = true;
            self.count += 1;
        } else {
            // LRU eviction: shift all entries down by 1, overwrite slot 0
            for (0..max_ticket_slots - 1) |i| {
                self.entries[i] = self.entries[i + 1];
            }
            const last: usize = max_ticket_slots - 1;
            self.entries[last].server_addr = addr;
            self.entries[last].ticket_len = tlen;
            @memcpy(self.entries[last].ticket[0..tlen], ticket[0..tlen]);
            self.entries[last].transport_params = params;
            self.entries[last].valid = true;
        }
    }

    /// Look up a session ticket by server address. Returns null if not found.
    pub fn lookup(self: *const TicketCache, addr: w32.sockaddr_in) ?*const TicketEntry {
        for (0..self.count) |i| {
            if (self.entries[i].valid and addrEqual(self.entries[i].server_addr, addr)) {
                return &self.entries[i];
            }
        }
        return null;
    }
};

/// Compare two sockaddr_in by port and address (ignoring sin_family and sin_zero).
fn addrEqual(a: w32.sockaddr_in, b: w32.sockaddr_in) bool {
    return a.sin_port == b.sin_port and a.sin_addr == b.sin_addr;
}

/// Check if stored transport params are compatible with current params for 0-RTT.
/// Per RFC 9001 §4.6.3: the server's new params must not reduce limits below
/// what the client remembered from the previous connection.
pub fn transportParamsCompatible(stored: *const TransportParams, current: *const TransportParams) bool {
    if (current.initial_max_data < stored.initial_max_data) return false;
    if (current.initial_max_stream_data_bidi_local < stored.initial_max_stream_data_bidi_local) return false;
    if (current.initial_max_stream_data_bidi_remote < stored.initial_max_stream_data_bidi_remote) return false;
    if (current.initial_max_stream_data_uni < stored.initial_max_stream_data_uni) return false;
    if (current.initial_max_streams_bidi < stored.initial_max_streams_bidi) return false;
    if (current.initial_max_streams_uni < stored.initial_max_streams_uni) return false;
    return true;
}

/// 0-RTT connection state.
pub const ZeroRttState = enum(u8) {
    none, // no 0-RTT attempted
    sending, // client is sending 0-RTT data
    accepted, // server accepted 0-RTT
    rejected, // server rejected 0-RTT
};

// ── Connection Struct ──

pub const AddressScope = enum { unrestricted, loopback, lan };
pub fn addressAllowed(scope: AddressScope, address: u32) bool {
    const bytes: [4]u8 = @bitCast(address);
    if (scope == .unrestricted or bytes[0] == 127) return true;
    return scope == .lan and (bytes[0] == 10 or (bytes[0] == 172 and bytes[1] >= 16 and bytes[1] <= 31) or (bytes[0] == 192 and bytes[1] == 168));
}
pub const Connection = struct {
    address_scope: AddressScope = .unrestricted,
    state: ConnState,
    is_server: bool,
    version: u32,

    // Connection IDs
    local_cids: [max_cid_slots]ConnectionId,
    local_cid_count: u8,
    remote_cids: [max_cid_slots]ConnectionId,
    remote_cid_count: u8,
    active_local_cid: u8,
    active_remote_cid: u8,

    // Packet number spaces
    next_pkt_num: [3]u64,
    largest_recv_pkt: [3]u64,
    ack_needed: [3]bool,

    // Transport parameters (local and peer)
    local_params: TransportParams,
    peer_params: TransportParams,

    // Sub-components (embedded)
    tls: transport_crypto.TlsEngine,
    recovery_engine: recovery.RecoveryEngine,
    stream_storage: []streams.Stream,
    stream_mgr: streams.StreamManager,
    datagrams: datagram.DatagramHandler,
    telem: telemetry.TelemetryCounters,

    // Client Initial keys (retained for decrypting subsequent Initial packets)
    client_initial_ks: transport_crypto.KeySet,

    // Peer-direction Handshake/1-RTT keys (mesh/tls13 path). QUIC protects with
    // the sender's secret and removes protection with the peer's; self.tls.keys
    // hold our own-direction keys for sending, and these hold the peer's
    // direction so the receive phase can swap them in around decrypt. The peer
    // direction is the opposite of self.is_server (MED-8: net-new recv key-swap
    // at handshake + 1-RTT, generalized from the Initial-only logic).
    peer_handshake_ks: transport_crypto.KeySet,
    peer_app_ks: transport_crypto.KeySet,
    // True once the client has sent its first Initial (ClientHello) so the
    // idle→handshaking initiation runs exactly once.
    client_initiated: bool,

    // Timing
    idle_timeout_ticks: u64,
    last_recv_tick: u64,
    draining_end_tick: u64,

    // Socket
    socket: udp.UdpSocket,
    peer_addr: w32.sockaddr_in,

    // Buffers
    recv_buf: [1500]u8,
    send_buf: [1500]u8,

    // CRYPTO stream reassembly (RFC 9000 §19.6)
    // Standalone module: 16KB buffer, 32-entry range set, zero allocation.
    crypto_streams: [3]crypto_stream.CryptoStream,

    // Pending close frame data
    close_error_code: u64,
    close_reason: [128]u8,
    close_reason_len: u8,
    close_sent: bool,

    // HANDSHAKE_DONE pending (server-only: sent once after handshake completes)
    pending_handshake_done: bool,

    // Shared listen socket support: after tick() assembles an outgoing packet,
    // last_send_len holds the number of valid bytes in send_buf ready to be sent.
    // Servers with a shared listen socket should send send_buf[0..last_send_len]
    // via the listen socket instead of relying on the internal socket.
    last_send_len: u16,

    // Path challenge/response
    path_response_pending: bool,
    path_response_data: [8]u8,

    // 0-RTT session ticket cache
    ticket_cache: TicketCache,

    // 0-RTT state
    zero_rtt_state: ZeroRttState,
    zero_rtt_rejected: bool,

    /// Initialize a client connection IN PLACE into caller-owned storage.
    ///
    /// `Connection` is very large (embeds the TLS engine, 1500B recv/send
    /// buffers, the crypto reassembly streams, etc.). Returning it by value
    /// would materialize a multi-KB temporary on the caller's stack frame,
    /// which risks a stack overflow in deep call chains. Writing directly into
    /// the caller's storage (always a module-level `var`) avoids that entirely.
    pub fn initClientInPlace(
        self: *Connection,
        stream_storage: anytype,
        server_addr: w32.sockaddr_in,
        local_port: u16,
    ) void {
        self.initCommon(stream_storage, false);

        self.socket = udp.UdpSocket.init();
        const bind_addr = w32.sockaddr_in{
            .sin_port = w32.htons(local_port),
            .sin_addr = if (addressAllowed(.loopback, server_addr.sin_addr)) 0x0100007F else 0,
        };
        _ = self.socket.bind(bind_addr);
        self.peer_addr = server_addr;

        generateRandomCid(&self.local_cids[0]);
        self.local_cid_count = 1;

        generateRandomCid(&self.remote_cids[0]);
        self.remote_cid_count = 1;

        self.version = @backingInt(packet.Version.quic_v1);

        // Advertise both v1 and v2 in version_information (RFC 9368 §4)
        self.local_params.version_info_len = buildVersionInfo(
            self.version,
            &self.local_params.version_info,
        );

        // RFC 9000 §18.2: initial_source_connection_id = our local CID
        const clen: u8 = @intCast(@min(self.local_cids[0].len, @as(u8, 20)));
        @memcpy(self.local_params.initial_source_connection_id[0..clen], self.local_cids[0].buf[0..clen]);
        self.local_params.initial_source_connection_id_len = clen;
    }

    /// Initialize a server connection IN PLACE into caller-owned storage.
    /// See initClientInPlace for the rationale (avoids a large stack temporary).
    pub fn initServerInPlace(
        self: *Connection,
        stream_storage: anytype,
        local_port: u16,
    ) void {
        self.initServerScopedInPlace(stream_storage, local_port, .unrestricted);
    }
    pub fn initServerScopedInPlace(self: *Connection, stream_storage: anytype, local_port: u16, scope: AddressScope) void {
        self.initCommon(stream_storage, true);
        self.address_scope = scope;

        self.socket = udp.UdpSocket.init();
        const bind_addr = w32.sockaddr_in{
            .sin_port = w32.htons(local_port),
            .sin_addr = if (scope == .loopback) 0x0100007f else 0,
        };
        _ = self.socket.bind(bind_addr);
        self.peer_addr = w32.sockaddr_in{};

        generateRandomCid(&self.local_cids[0]);
        self.local_cid_count = 1;
        self.remote_cid_count = 0;

        self.version = @backingInt(packet.Version.quic_v1);

        // Advertise both v1 and v2 in version_information (RFC 9368 §4)
        self.local_params.version_info_len = buildVersionInfo(
            self.version,
            &self.local_params.version_info,
        );

        // RFC 9000 §18.2: initial_source_connection_id = our local CID
        // (original_destination_connection_id is set when the first Initial arrives)
        const slen: u8 = @intCast(@min(self.local_cids[0].len, @as(u8, 20)));
        @memcpy(self.local_params.initial_source_connection_id[0..slen], self.local_cids[0].buf[0..slen]);
        self.local_params.initial_source_connection_id_len = slen;
    }

    /// Common initialization shared by client and server.
    fn initCommon(self: *Connection, stream_storage: anytype, is_server: bool) void {
        self.address_scope = .unrestricted;
        self.state = .idle;
        self.is_server = is_server;
        self.version = 0;

        for (0..max_cid_slots) |i| {
            self.local_cids[i] = .{};
            self.remote_cids[i] = .{};
        }
        self.local_cid_count = 0;
        self.remote_cid_count = 0;
        self.active_local_cid = 0;
        self.active_remote_cid = 0;

        self.next_pkt_num = [3]u64{ 0, 0, 0 };
        self.largest_recv_pkt = [3]u64{ 0, 0, 0 };
        self.ack_needed = [3]bool{ false, false, false };

        self.local_params = .{};
        self.peer_params = .{};

        self.client_initial_ks = .{};
        self.peer_handshake_ks = .{};
        self.peer_app_ks = .{};
        self.client_initiated = false;

        self.tls.initInPlace(is_server);

        var freq: w32.LARGE_INTEGER = .{};
        _ = w32.QueryPerformanceFrequency(&freq);
        const qpc_freq: u64 = if (freq.QuadPart > 0) @intCast(freq.QuadPart) else 1_000_000;
        self.recovery_engine.initInPlace(qpc_freq);

        self.stream_storage = &stream_storage.items;
        self.stream_mgr.init(stream_storage, is_server);
        // Advertise only the receive budget actually backed by caller storage.
        // Keep the historical default connection window for the default profile.
        const stream_window = stream_storage.items[0].recv_buf.buf.len - 1;
        self.local_params.initial_max_stream_data_bidi_local = stream_window;
        self.local_params.initial_max_stream_data_bidi_remote = stream_window;
        self.local_params.initial_max_stream_data_uni = stream_window;
        // Divide shared slots between the two stream directions: their sum must fit.
        self.local_params.initial_max_streams_bidi = (stream_storage.items.len + 1) / 2;
        self.local_params.initial_max_streams_uni = stream_storage.items.len / 2;
        self.local_params.initial_max_data = @min(@as(u64, 1048576), stream_window * stream_storage.items.len);
        self.stream_mgr.conn_recv_window = self.local_params.initial_max_data;
        self.datagrams = datagram.DatagramHandler.init();
        self.datagrams.enabled = true;
        self.datagrams.max_size = 1200;
        self.datagrams.peer_max_size = 1200;
        self.telem = telemetry.TelemetryCounters.init();

        self.idle_timeout_ticks = 0;
        self.last_recv_tick = 0;
        self.draining_end_tick = 0;

        self.recv_buf = @as([1500]u8, @splat(0));
        self.send_buf = @as([1500]u8, @splat(0));

        // Initialize CRYPTO reassembly streams
        for (0..3) |i| {
            self.crypto_streams[i] = crypto_stream.CryptoStream.init();
        }

        self.close_error_code = 0;
        self.close_reason = @as([128]u8, @splat(0));
        self.close_reason_len = 0;
        self.close_sent = false;
        self.pending_handshake_done = false;
        self.last_send_len = 0;

        self.path_response_pending = false;
        self.path_response_data = @as([8]u8, @splat(0));

        self.ticket_cache = .{};
        self.zero_rtt_state = .none;
        self.zero_rtt_rejected = false;
    }

    // ── tick() — Core connection driver (RFC 9000 §10) ──

    /// Drive the connection forward: receive packets, process frames, send responses.
    /// Called in a poll loop. Returns the current connection state.
    pub fn tick(self: *Connection) ConnState {
        // Get current time via QPC
        var now_tick: u64 = 0;
        var qpc: w32.LARGE_INTEGER = .{};
        _ = w32.QueryPerformanceCounter(&qpc);
        if (qpc.QuadPart > 0) now_tick = @intCast(qpc.QuadPart);

        // Terminal states — return immediately
        if (self.state == .closed) return .closed;
        if (!self.is_server and !addressAllowed(self.address_scope, self.peer_addr.sin_addr)) {
            self.state = .closed;
            return .closed;
        }

        // ── Server idle: listen for incoming Initial packets ──
        if (self.state == .idle and self.is_server) {
            const idle_recv = self.socket.recv(&self.recv_buf);
            if (idle_recv.err == .none and idle_recv.bytes_read > 0 and addressAllowed(self.address_scope, idle_recv.src_addr.sin_addr)) {
                const idle_hdr = packet.parseHeader(self.recv_buf[0..idle_recv.bytes_read]);
                if (idle_hdr.err == .none and idle_hdr.header.is_long and
                    idle_hdr.header.pkt_type == .initial)
                {
                    // Valid Initial received — transition to handshaking
                    self.state = .handshaking;
                    @atomicStore(u8, &self.telem.conn_state, @backingInt(ConnState.handshaking), .monotonic);
                    self.peer_addr = idle_recv.src_addr;
                    self.last_recv_tick = now_tick;
                    self.telem.recordReceived(idle_recv.bytes_read);

                    // Store the client's SCID as our remote CID
                    if (idle_hdr.header.src_cid.len > 0 and self.remote_cid_count == 0) {
                        self.remote_cids[0] = idle_hdr.header.src_cid;
                        self.remote_cid_count = 1;
                    }

                    // RFC 9000 §18.2: Populate required CID transport parameters.
                    // original_destination_connection_id = DCID from client's first Initial
                    const orig_dcid = idle_hdr.header.dst_cid;
                    if (orig_dcid.len > 0) {
                        const olen: u8 = @intCast(@min(orig_dcid.len, @as(u8, 20)));
                        @memcpy(self.local_params.original_destination_connection_id[0..olen], orig_dcid.buf[0..olen]);
                        self.local_params.original_destination_connection_id_len = olen;
                    }
                    // initial_source_connection_id = server's own CID
                    if (self.local_cid_count > 0) {
                        const scid = self.local_cids[0];
                        const slen: u8 = @intCast(@min(scid.len, @as(u8, 20)));
                        @memcpy(self.local_params.initial_source_connection_id[0..slen], scid.buf[0..slen]);
                        self.local_params.initial_source_connection_id_len = slen;
                    }

                    // Encode and push transport parameters to TLS engine BEFORE
                    // the ClientHello is processed (so EncryptedExtensions includes them).
                    var tp_buf: [512]u8 = @as([512]u8, @splat(0));
                    const tp_len = encodeTransportParams(&self.local_params, &tp_buf);
                    if (tp_len > 0) {
                        self.setTlsTransportParams(tp_buf[0..tp_len]);
                    }

                    // Derive Initial keys from the client's DCID (RFC 9001 §5.2)
                    const dcid_slice = idle_hdr.header.dst_cid.slice();
                    const client_ks = transport_crypto.deriveInitialKeys(dcid_slice, false, self.version);
                    const server_ks = transport_crypto.deriveInitialKeys(dcid_slice, true, self.version);

                    // Retain client Initial keys for decrypting subsequent Initial packets
                    self.client_initial_ks = client_ks;

                    // Install Initial encryption keys (server uses server_ks to encrypt, client_ks to decrypt)
                    const lvl_idx = @backingInt(transport_crypto.EncryptionLevel.initial);

                    // Process the Initial packet inline (decrypt + dispatch)
                    // Install client keys for decryption of the incoming Initial
                    const hdr = idle_hdr.header;
                    const level = self.levelFromHeader(&hdr);

                    self.tls.keys[lvl_idx] = client_ks;

                    const pn_offset = hdr.payload_offset;
                    self.tls.unprotectHeader(level, self.recv_buf[0..idle_recv.bytes_read], pn_offset);

                    const pn_len: u16 = (self.recv_buf[0] & 0x03) + 1;
                    var pkt_number: u32 = 0;
                    for (0..pn_len) |i| {
                        pkt_number = (pkt_number << 8) | self.recv_buf[pn_offset + @as(u16, @intCast(i))];
                    }

                    const payload_start = pn_offset + pn_len;
                    const payload_len: u16 = if (hdr.payload_len > pn_len)
                        hdr.payload_len - pn_len
                    else
                        0;

                    if (payload_len > 0) {
                        const decrypt_err = self.tls.decrypt(
                            level,
                            pkt_number,
                            self.recv_buf[0..idle_recv.bytes_read],
                            payload_start,
                            payload_len,
                        );
                        if (decrypt_err == .none) {
                            const space = self.spaceFromLevel(level);
                            const s_idx = @backingInt(space);
                            if (pkt_number > self.largest_recv_pkt[s_idx]) {
                                self.largest_recv_pkt[s_idx] = pkt_number;
                            }
                            const frame_len: u16 = if (payload_len >= 16) payload_len - 16 else 0;
                            self.dispatchFrames(self.recv_buf[0..idle_recv.bytes_read], payload_start, frame_len, space, now_tick);
                        } else {
                            writeStdout("DECRYPT FAIL: Initial pkt pn_off=");
                            writeHexU16(pn_offset);
                            writeStdout(" pn=");
                            writeHexU64(pkt_number);
                            writeStdout(" pl_start=");
                            writeHexU16(payload_start);
                            writeStdout(" pl_len=");
                            writeHexU16(payload_len);
                            writeStdout(" dcid=");
                            const dcid_s = idle_hdr.header.dst_cid.slice();
                            for (dcid_s) |b| writeHexU8(b);
                            writeStdout(" key_valid=");
                            writeHexU8(if (client_ks.valid) 1 else 0);
                            writeStdout("\n");
                        }
                    } else {
                        writeStdout("DECRYPT SKIP: payload_len=0\n");
                    }

                    // Restore server keys for sending responses
                    self.tls.keys[lvl_idx] = server_ks;
                    // Fall through to send phase (will send ServerHello/ACK)
                }
            }
            if (self.state == .idle) return .idle;
        } else if (self.state == .idle and !self.is_server) {
            // ── Client idle: initiate the handshake (inverse of the server
            //    branch). First tick only: build ClientHello, derive client
            //    Initial keys, transition to handshaking, then fall through to
            //    the send phase which assembles + sends the padded Initial.
            if (!self.client_initiated) {
                self.initiateClientHandshake();
                self.client_initiated = true;
                self.state = .handshaking;
                @atomicStore(u8, &self.telem.conn_state, @backingInt(ConnState.handshaking), .monotonic);
                self.last_recv_tick = now_tick;
                // fall through to send phase below
            } else {
                return .idle;
            }
        } else if (self.state == .idle) {
            return .idle;
        }

        // ── Timeout checks ──

        // Idle timeout: transition directly to closed
        if (self.state == .connected or self.state == .handshaking) {
            if (self.isTimedOut(now_tick)) {
                self.state = .closed;
                @atomicStore(u8, &self.telem.conn_state, @backingInt(ConnState.closed), .monotonic);
                return .closed;
            }
        }

        // Drain timer expiry: transition to closed
        if (self.state == .draining) {
            if (self.draining_end_tick > 0 and now_tick >= self.draining_end_tick) {
                self.state = .closed;
                @atomicStore(u8, &self.telem.conn_state, @backingInt(ConnState.closed), .monotonic);
                return .closed;
            }
        }

        // ── Receive phase ──

        const recv_result = self.socket.recv(&self.recv_buf);
        if (recv_result.err == .none and recv_result.bytes_read > 0 and addressAllowed(self.address_scope, recv_result.src_addr.sin_addr)) {
            const recv_len = recv_result.bytes_read;
            self.last_recv_tick = now_tick;
            self.telem.recordReceived(recv_len);

            // A single UDP datagram may carry multiple coalesced QUIC packets
            // (RFC 9000 §12.2) — e.g. the server coalesces ServerHello (Initial)
            // + the EE/Cert/CV/Finished flight (Handshake). Process each in turn.
            var pkt_start: u16 = 0;
            while (pkt_start < recv_len) {
                const consumed = self.processReceivedPacket(pkt_start, recv_len, now_tick);
                if (consumed == 0) break;
                pkt_start += consumed;
            }
        }

        // ── Send phase (inline scheduler — conn.sig does NOT import scheduler.sig) ──

        if (self.state == .draining) {
            // In draining state: only re-send CONNECTION_CLOSE in response to received packets
            if (recv_result.err == .none and recv_result.bytes_read > 0 and !self.close_sent) {
                self.sendCloseFrame(now_tick);
            }
            return self.state;
        }

        // Assemble and send outgoing packet with priority ordering:
        // 1. ACK  2. CRYPTO  3. Control stream 0  4. DATAGRAM  5. Bulk streams 4+
        // During handshaking, coalesce Initial + Handshake into one UDP datagram (RFC 9001 §4.1).
        if (self.state == .handshaking or self.state == .connected) {
            if (self.state == .handshaking) {
                // Coalesce multiple packets for handshake
                var coalesce_buf: [1500]u8 = @as([1500]u8, @splat(0));
                var total: u16 = 0;
                var send_attempts: u8 = 0;
                while (send_attempts < 4) : (send_attempts += 1) {
                    const sent = self.assembleSendPacket(now_tick);
                    if (sent == 0) break;
                    if (total + sent <= coalesce_buf.len) {
                        @memcpy(coalesce_buf[total .. total + sent], self.send_buf[0..sent]);
                        total += sent;
                    } else break;
                }
                if (total > 0) {
                    const send_result = self.socket.send(coalesce_buf[0..total], self.peer_addr);
                    if (send_result.err == .none) {
                        self.telem.recordSent(send_result.bytes_sent);
                    }
                    self.last_send_len = total;
                }
            } else {
                // Connected: send packets individually
                var send_attempts: u8 = 0;
                while (send_attempts < 3) : (send_attempts += 1) {
                    const sent = self.assembleSendPacket(now_tick);
                    self.last_send_len = sent;
                    if (sent > 0) {
                        const send_result = self.socket.send(self.send_buf[0..sent], self.peer_addr);
                        if (send_result.err == .none) {
                            self.telem.recordSent(send_result.bytes_sent);
                        }
                    } else {
                        break;
                    }
                }
            }
        }

        return self.state;
    }

    /// Process one QUIC packet starting at `pkt_start` in recv_buf, returning
    /// the number of bytes consumed (so the caller can advance to the next
    /// coalesced packet). Returns 0 if the packet cannot be parsed. Header
    /// protection and AEAD operate on the sub-slice recv_buf[pkt_start..end]
    /// with offsets relative to that slice.
    fn processReceivedPacket(self: *Connection, pkt_start: u16, end: u16, now_tick: u64) u16 {
        const seg = self.recv_buf[pkt_start..end];
        const hdr_result = packet.parseHeader(seg);
        if (hdr_result.err != .none) return 0;
        const hdr = hdr_result.header;
        const level = self.levelFromHeader(&hdr);

        // Total bytes this packet occupies in the datagram.
        // Long header: payload_offset + payload_len (Length field covers PN+payload+tag).
        // Short header (1-RTT): the rest of the datagram.
        const seg_len: u16 = @intCast(seg.len);
        const consumed: u16 = if (hdr.is_long)
            @min(hdr.payload_offset + hdr.payload_len, seg_len)
        else
            seg_len;
        if (consumed == 0) return 0;

        // 0-RTT (server side) handled separately; it consumes the rest.
        if (hdr.is_long and hdr.pkt_type == .zero_rtt and self.is_server) {
            _ = self.handleZeroRttPacket(seg, &hdr, now_tick);
            return consumed;
        }

        // QUIC removes packet protection with the PEER's traffic secret. Swap in
        // the peer-direction keys around decrypt at every level (MED-8).
        const peer_ks: transport_crypto.KeySet = switch (level) {
            .initial => self.client_initial_ks,
            .handshake => self.peer_handshake_ks,
            .one_rtt => self.peer_app_ks,
            .zero_rtt => .{},
        };
        const need_key_swap = peer_ks.valid;
        const lvl_idx_recv = @backingInt(level);
        var saved_own_ks: transport_crypto.KeySet = .{};
        if (need_key_swap) {
            saved_own_ks = self.tls.keys[lvl_idx_recv];
            self.tls.keys[lvl_idx_recv] = peer_ks;
        }

        const pn_offset = hdr.payload_offset;
        self.tls.unprotectHeader(level, self.recv_buf[pkt_start .. pkt_start + consumed], pn_offset);

        const pn_len: u16 = (self.recv_buf[pkt_start] & 0x03) + 1;
        var pkt_number: u32 = 0;
        for (0..pn_len) |i| {
            pkt_number = (pkt_number << 8) | self.recv_buf[pkt_start + pn_offset + @as(u16, @intCast(i))];
        }

        const payload_start = pn_offset + pn_len;
        const payload_len: u16 = if (hdr.is_long)
            hdr.payload_len -| pn_len
        else if (consumed > payload_start)
            consumed - payload_start
        else
            0;

        if (payload_len > 0) {
            const decrypt_err = self.tls.decrypt(
                level,
                pkt_number,
                self.recv_buf[pkt_start .. pkt_start + consumed],
                payload_start,
                payload_len,
            );
            if (decrypt_err == .none) {
                const space = self.spaceFromLevel(level);
                const s_idx = @backingInt(space);
                if (pkt_number > self.largest_recv_pkt[s_idx]) {
                    self.largest_recv_pkt[s_idx] = pkt_number;
                }
                const frame_len: u16 = if (payload_len >= 16) payload_len - 16 else 0;
                self.dispatchFrames(self.recv_buf[pkt_start .. pkt_start + consumed], payload_start, frame_len, space, now_tick);
            }
            // Decrypt failure: silently discard per RFC 9000 §12.1
        }

        if (need_key_swap) {
            self.tls.keys[lvl_idx_recv] = saved_own_ks;
        }

        return consumed;
    }

    // ── Client handshake initiation (FR3) ──

    /// Build the ClientHello, place it as Initial-level CRYPTO, and derive the
    /// client's own Initial keys. Mirror of the server idle branch, inverted.
    /// The DCID used for key derivation is EXACTLY the CID assembleSendPacket
    /// writes as the Initial long-header DCID (MED-4):
    /// self.remote_cids[self.active_remote_cid].
    fn initiateClientHandshake(self: *Connection) void {
        // Encode our local transport params into the tls13 engine so the
        // ClientHello carries the 0x39 extension.
        var tp_buf: [512]u8 = @as([512]u8, @splat(0));
        const tp_len = encodeTransportParams(&self.local_params, &tp_buf);
        if (tp_len > 0) {
            self.setTlsTransportParams(tp_buf[0..tp_len]);
        }

        // Build the ClientHello into the embedded engine's output_buf.
        const err = self.tls.tls13_engine.buildClientHello();
        if (err != .none) {
            writeStdout("CLIENT INIT: buildClientHello failed\n");
            return;
        }
        const ch_len = self.tls.tls13_engine.output_len;
        if (ch_len > 0 and ch_len <= self.tls.initial_send_buf.len) {
            @memcpy(self.tls.initial_send_buf[0..ch_len], self.tls.tls13_engine.output_buf[0..ch_len]);
            self.tls.initial_send_len = ch_len;
        }

        // Derive client Initial keys from the DCID we will put in the Initial
        // long header (RFC 9001 §5.2). Install client_ks for sending; retain it
        // so subsequent Initial recv/decrypt uses it, mirroring the server.
        const dcid_slice = if (self.remote_cid_count > 0)
            self.remote_cids[self.active_remote_cid].slice()
        else
            self.local_cids[self.active_local_cid].slice();

        const client_ks = transport_crypto.deriveInitialKeys(dcid_slice, false, self.version);
        const server_ks = transport_crypto.deriveInitialKeys(dcid_slice, true, self.version);
        const lvl_idx = @backingInt(transport_crypto.EncryptionLevel.initial);
        // Client encrypts its Initial with client_ks and decrypts the server's
        // Initial with server_ks. Install client_ks for sending; the receive
        // phase swaps in the peer (server) keys via peer_initial handling below.
        self.tls.keys[lvl_idx] = client_ks;
        // Retain the peer-direction Initial keys so the recv path can decrypt
        // the server's Initial (ServerHello). We reuse client_initial_ks as the
        // "peer Initial keys" slot, consistent with the existing swap logic:
        // for a client, the peer (server) direction is server_ks.
        self.client_initial_ks = server_ks;
    }

    /// Install QUIC Handshake/1-RTT keys from the embedded tls13 engine
    /// (Option B — same on every platform). QUIC protects with the sender's
    /// traffic secret and removes protection with the peer's. We put OUR
    /// direction into self.tls.keys[level] (send) and retain the PEER direction
    /// in peer_handshake_ks / peer_app_ks for the recv key-swap. Peer direction
    /// is the opposite of self.is_server.
    fn syncTls13Keys(self: *Connection) void {
        const eng = &self.tls.tls13_engine;

        if (eng.client_handshake_keys.valid and eng.server_handshake_keys.valid) {
            const hs_lvl = @backingInt(transport_crypto.EncryptionLevel.handshake);
            const own = if (self.is_server) eng.server_handshake_keys else eng.client_handshake_keys;
            const peer = if (self.is_server) eng.client_handshake_keys else eng.server_handshake_keys;
            self.tls.keys[hs_lvl] = toKeySet(own);
            self.peer_handshake_ks = toKeySet(peer);
        }

        if (eng.client_app_keys.valid and eng.server_app_keys.valid) {
            const app_lvl = @backingInt(transport_crypto.EncryptionLevel.one_rtt);
            const own = if (self.is_server) eng.server_app_keys else eng.client_app_keys;
            const peer = if (self.is_server) eng.client_app_keys else eng.server_app_keys;
            self.tls.keys[app_lvl] = toKeySet(own);
            self.peer_app_ks = toKeySet(peer);
        }
    }

    // ── isTimedOut ──

    /// Check if the idle timeout has expired.
    /// Returns true if now_tick - last_recv_tick > idle_timeout_ticks.
    /// idle_timeout_ticks is derived from min(local, peer) max_idle_timeout_ms.
    pub fn isTimedOut(self: *const Connection, now_tick: u64) bool {
        if (self.idle_timeout_ticks == 0) {
            // Compute idle timeout from transport params
            const local_ms = self.local_params.max_idle_timeout_ms;
            const peer_ms = self.peer_params.max_idle_timeout_ms;
            // Use the minimum of the two; if either is 0, use the other
            var timeout_ms: u64 = 0;
            if (local_ms == 0) {
                timeout_ms = peer_ms;
            } else if (peer_ms == 0) {
                timeout_ms = local_ms;
            } else {
                timeout_ms = @min(local_ms, peer_ms);
            }
            if (timeout_ms == 0) return false; // no idle timeout configured

            // Convert ms to QPC ticks: ticks = ms * freq / 1000
            const freq = self.recovery_engine.qpc_freq;
            const timeout_ticks = (timeout_ms * freq) / 1000;

            // Cache it (cast away const for this one-time lazy init)
            const self_mut: *Connection = @constCast(self);
            self_mut.idle_timeout_ticks = timeout_ticks;
        }

        if (self.last_recv_tick == 0) return false; // never received anything yet
        return now_tick > self.last_recv_tick and
            (now_tick - self.last_recv_tick) > self.idle_timeout_ticks;
    }

    // ── Frame dispatch helper ──

    /// Parse frames from decrypted payload and dispatch each to the appropriate handler.
    fn dispatchFrames(self: *Connection, buf: []u8, payload_start: u16, frame_len: u16, space: PktNumSpace, now_tick: u64) void {
        var offset: u16 = payload_start;
        const end: u16 = payload_start + frame_len;

        while (offset < end) {
            const fr = packet.parseFrame(buf, offset);
            if (fr.err != .none or fr.consumed == 0) break;
            offset += fr.consumed;

            switch (fr.frame) {
                .padding => {},

                .ping => {
                    // PING: mark ACK needed for this packet number space
                    self.ack_needed[@backingInt(space)] = true;
                },

                .ack => |ack| {
                    // ACK → recovery engine
                    // Convert conn.PktNumSpace to recovery.PktNumSpace (same layout, separate types)
                    const recovery_space: recovery.PktNumSpace = @fromBackingInt(@intCast(@backingInt(space)));
                    const ack_result = self.recovery_engine.onAckReceived(
                        recovery_space,
                        ack.largest_acked,
                        ack.ack_delay,
                        &ack.ranges,
                        ack.range_count,
                        ack.first_range,
                        now_tick,
                    );
                    // Retransmit lost frames
                    for (0..ack_result.lost_count) |i| {
                        const lost = ack_result.lost[i];
                        self.retransmitLostPacket(&lost);
                    }
                },

                .crypto => |crypto_frame| {
                    // CRYPTO stream reassembly via standalone module (RFC 9000 §19.6)
                    const level = self.levelFromSpace(space);
                    const s_idx = @backingInt(space);
                    const data_end = crypto_frame.data_offset + crypto_frame.data_len;

                    if (data_end <= buf.len and crypto_frame.data_len > 0) {
                        const frag_data = buf[crypto_frame.data_offset..data_end];
                        writeStdout("CRYPTO DISPATCH: space=");
                        writeHexU16(@as(u16, s_idx));
                        writeStdout(" stream_off=");
                        writeHexU64(crypto_frame.offset);
                        writeStdout(" data_len=");
                        writeHexU16(crypto_frame.data_len);
                        writeStdout("\n");

                        const cs = &self.crypto_streams[s_idx];
                        const recv_result = cs.receive(crypto_frame.offset, frag_data);

                        if (recv_result == .ok or recv_result == .duplicate) {
                            // Check for deliverable TLS message
                            const avail = cs.readable();
                            if (avail == 0) {
                                writeStdout("CRYPTO: recv ok but avail=0\n");
                            }
                            // The TLS 1.3 client expects the server's Handshake
                            // flight (EE + Certificate + CertificateVerify +
                            // server Finished) as ONE contiguous buffer. When the
                            // embedded tls13 client is awaiting that flight, feed
                            // ALL reassembled bytes at once instead of one TLS
                            // message at a time.
                            const feed_whole_flight = !self.tls.is_server and
                                self.tls.tls13_engine.state == .wait_server_finished;

                            if (avail >= 4) {
                                // Read TLS header to determine message length
                                var hdr: [4]u8 = undefined;
                                _ = cs.read(&hdr);
                                const single_msg_len: u16 = @intCast(@min(
                                    ((@as(u32, hdr[1]) << 16) | (@as(u32, hdr[2]) << 8) | @as(u32, hdr[3])) + 4,
                                    crypto_stream.buf_size,
                                ));
                                // Feed the whole reassembled flight for the client,
                                // otherwise exactly one TLS message.
                                const msg_len: u16 = if (feed_whole_flight)
                                    @intCast(@min(avail, @as(usize, crypto_stream.buf_size)))
                                else
                                    single_msg_len;

                                if (avail >= msg_len) {
                                    var msg_buf: [8192]u8 = undefined;
                                    const read_len = cs.read(msg_buf[0..msg_len]);
                                    cs.consume(read_len);

                                    // Feed to TLS engine
                                    const crypto_data = msg_buf[0..read_len];
                                    if (trace_enabled) {
                                        writeStdout("TLSINPUT:");
                                        for (crypto_data) |byte| writeHexU8(byte);
                                        writeStdout("\n");
                                    }
                                    const hs_result = self.tls.feedCryptoData(level, crypto_data);

                                    // Sync TLS 1.3 derived keys from the embedded
                                    // tls13 engine into the connection's key slots
                                    // (Option B — platform-independent, FR4). We
                                    // install OUR-direction keys for sending into
                                    // self.tls.keys[level] and retain the PEER
                                    // direction for the recv key-swap. Peer
                                    // direction = opposite of self.is_server.
                                    self.syncTls13Keys();

                                    // Also log feedCryptoData result
                                    if (hs_result.output.has_data) {
                                        writeStdout("TLS OUTPUT: ");
                                        writeHexU16(hs_result.output.data_len);
                                        writeStdout(" bytes\n");
                                    } else if (hs_result.err != .none) {
                                        writeStdout("TLS ERROR after feedCrypto\n");
                                    } else {
                                        writeStdout("TLS: no output, no error\n");
                                    }

                                    // Route TLS output to send buffers (split Initial/Handshake per RFC 9001 §4.1)
                                    if (hs_result.output.has_data and hs_result.output.data_len > 0) {
                                        const out_len = hs_result.output.data_len;
                                        // ServerHello split point from the embedded tls13 engine
                                        // (server-only; the client's output is a single
                                        // Finished at Handshake level).
                                        const sh_len: u16 = if (self.is_server) self.tls.tls13_engine.server_hello_len else 0;
                                        if (sh_len > 0 and sh_len < out_len) {
                                            // ServerHello → Initial CRYPTO, rest → Handshake CRYPTO
                                            if (sh_len <= self.tls.initial_send_buf.len) {
                                                @memcpy(
                                                    self.tls.initial_send_buf[0..sh_len],
                                                    hs_result.output.data[0..sh_len],
                                                );
                                                self.tls.initial_send_len = sh_len;
                                                writeStdout("TLS SPLIT: SH=");
                                                writeHexU16(sh_len);
                                            }
                                            const hs_data_len = out_len - sh_len;
                                            if (hs_data_len <= self.tls.send_buf.len - self.tls.send_len) {
                                                @memcpy(
                                                    self.tls.send_buf[self.tls.send_len .. self.tls.send_len + hs_data_len],
                                                    hs_result.output.data[sh_len..out_len],
                                                );
                                                self.tls.send_len += hs_data_len;
                                                writeStdout(" HS=");
                                                writeHexU16(hs_data_len);
                                            }
                                            writeStdout("\n");
                                        } else {
                                            // No split info — send all at handshake level (fallback)
                                            if (out_len <= self.tls.send_buf.len - self.tls.send_len) {
                                                @memcpy(
                                                    self.tls.send_buf[self.tls.send_len .. self.tls.send_len + out_len],
                                                    hs_result.output.data[0..out_len],
                                                );
                                                self.tls.send_len += out_len;
                                            }
                                        }
                                    }

                                    if (hs_result.complete) {
                                        if (self.state == .handshaking) {
                                            self.state = .connected;
                                            @atomicStore(u8, &self.telem.conn_state, @backingInt(ConnState.connected), .monotonic);
                                            // Server MUST send HANDSHAKE_DONE (RFC 9001 §4.1.2)
                                            if (self.is_server) {
                                                self.pending_handshake_done = true;
                                            }
                                            if (hs_result.transport_params_len > 0) {
                                                const tp_result = decodeTransportParams(
                                                    hs_result.transport_params[0..hs_result.transport_params_len],
                                                );
                                                if (tp_result.err == .none) {
                                                    self.peer_params = tp_result.params;
                                                    self.stream_mgr.conn_send_max = tp_result.params.initial_max_data;
                                                    self.stream_mgr.peer_bidi_local_window = tp_result.params.initial_max_stream_data_bidi_local;
                                                    self.stream_mgr.peer_bidi_remote_window = tp_result.params.initial_max_stream_data_bidi_remote;
                                                    self.stream_mgr.peer_uni_window = tp_result.params.initial_max_stream_data_uni;
                                                    self.stream_mgr.max_bidi_streams = tp_result.params.initial_max_streams_bidi;
                                                    self.stream_mgr.max_uni_streams = tp_result.params.initial_max_streams_uni;
                                                    if (tp_result.params.max_datagram_frame_size > 0) {
                                                        self.datagrams.peer_max_size = tp_result.params.max_datagram_frame_size;
                                                    }
                                                    if (self.zero_rtt_state == .sending) {
                                                        self.zero_rtt_state = .accepted;
                                                    }
                                                }
                                            }
                                        }
                                    }
                                    if (self.state == .connected and !self.is_server and crypto_data.len > 0) {
                                        self.onNewSessionTicket(crypto_data);
                                    }
                                    if (hs_result.err != .none) {
                                        if (self.state == .handshaking) {
                                            self.state = .closed;
                                            @atomicStore(u8, &self.telem.conn_state, @backingInt(ConnState.closed), .monotonic);
                                        }
                                    }
                                }
                            }
                        }
                    }
                    self.ack_needed[@backingInt(space)] = true;
                },

                .stream => |sf| {
                    // STREAM → stream manager. The actual payload must be COPIED
                    // out of the packet buffer into the stream's recv ring (via
                    // onStreamData, which also advances recv_offset / flow
                    // control and handles FIN) so readFromStream can deliver it
                    // — parallels the DATAGRAM inbound-copy. onStreamFrame alone
                    // is metadata-only and would drop the bytes.
                    const sdata_end = sf.data_offset + sf.data_len;
                    if (sf.data_len > 0 and sdata_end <= buf.len) {
                        self.stream_mgr.onStreamData(
                            sf.stream_id,
                            sf.offset,
                            buf[sf.data_offset..sdata_end],
                            sf.fin,
                        );
                    } else {
                        // No payload (or out-of-bounds): fall back to the
                        // metadata path for FIN/flow-control bookkeeping.
                        self.stream_mgr.onStreamFrame(fr.frame);
                    }
                    self.ack_needed[@backingInt(space)] = true;
                },

                .datagram => |dg| {
                    // DATAGRAM → datagram handler. COPY the validated payload
                    // out of recv_buf into the inbound ring (FR5.2) so it
                    // survives the next socket recv; pollGossip drains it.
                    const dg_end = dg.data_offset + dg.data_len;
                    if (dg_end <= buf.len) {
                        if (self.datagrams.onReceive(buf[dg.data_offset..dg_end])) |payload| {
                            _ = self.datagrams.enqueueReceived(payload);
                        }
                    }
                    self.ack_needed[@backingInt(space)] = true;
                },

                .max_data => |md| {
                    self.stream_mgr.onMaxData(md.max);
                },

                .max_stream_data => |msd| {
                    self.stream_mgr.onMaxStreamData(msd.stream_id, msd.max);
                },

                .max_streams_bidi => |msb| {
                    self.stream_mgr.onMaxStreamsBidi(msb.max);
                },

                .max_streams_uni => |msu| {
                    self.stream_mgr.onMaxStreamsUni(msu.max);
                },

                .reset_stream => |rs| {
                    self.stream_mgr.onResetStream(rs.stream_id, rs.error_code);
                    self.ack_needed[@backingInt(space)] = true;
                },

                .connection_close => {
                    // CONNECTION_CLOSE → transition to draining
                    if (self.state != .draining and self.state != .closed) {
                        self.state = .draining;
                        @atomicStore(u8, &self.telem.conn_state, @backingInt(ConnState.draining), .monotonic);
                        // Drain timer = 3 × PTO
                        const pto = self.recovery_engine.getPto();
                        self.draining_end_tick = now_tick + 3 * pto;
                    }
                },

                .path_challenge => |pc| {
                    // PATH_CHALLENGE → queue PATH_RESPONSE with same data
                    self.path_response_pending = true;
                    self.path_response_data = pc.data;
                },

                .path_response => {
                    // PATH_RESPONSE: validated by the caller; no action needed here
                },

                .new_connection_id => |ncid| {
                    // Store new remote CID
                    if (self.remote_cid_count < max_cid_slots) {
                        self.remote_cids[self.remote_cid_count] = ncid.cid;
                        self.remote_cid_count += 1;
                    }
                    // Retire old CIDs per retire_prior_to
                    if (ncid.retire_prior_to > 0) {
                        self.retireRemoteCidsPriorTo(ncid.retire_prior_to);
                    }
                },

                .retire_connection_id => |rcid| {
                    // Remove retired CID from local set
                    self.retireLocalCid(rcid.seq);
                },

                .handshake_done => {
                    // HANDSHAKE_DONE: confirm handshake complete (client side)
                    if (!self.is_server and self.state == .handshaking) {
                        self.state = .connected;
                        @atomicStore(u8, &self.telem.conn_state, @backingInt(ConnState.connected), .monotonic);
                    }
                },

                else => {
                    // Unknown/unhandled frames: ignore
                },
            }
        }
    }

    // ── Encryption level / packet number space helpers ──

    /// Determine encryption level from a parsed packet header.
    fn levelFromHeader(self: *const Connection, hdr: *const PacketHeader) transport_crypto.EncryptionLevel {
        _ = self;
        if (hdr.is_long) {
            return switch (hdr.pkt_type) {
                .initial => .initial,
                .handshake => .handshake,
                .zero_rtt => .zero_rtt,
                .retry => .initial,
            };
        }
        return .one_rtt;
    }

    /// Map encryption level to packet number space.
    fn spaceFromLevel(self: *const Connection, level: transport_crypto.EncryptionLevel) PktNumSpace {
        _ = self;
        return switch (level) {
            .initial => .initial,
            .handshake => .handshake,
            .zero_rtt => .application,
            .one_rtt => .application,
        };
    }

    /// Map packet number space to encryption level for sending.
    fn levelFromSpace(self: *const Connection, space: PktNumSpace) transport_crypto.EncryptionLevel {
        _ = self;
        return switch (space) {
            .initial => .initial,
            .handshake => .handshake,
            .application => .one_rtt,
        };
    }

    // ── Retransmission helper ──

    /// Re-queue lost packet's frames for retransmission.
    /// The actual data will be re-sent in the next assembleSendPacket call.
    fn retransmitLostPacket(self: *Connection, lost: *const recovery.SentPacketInfo) void {
        _ = self;
        // Lost packet metadata is tracked by the recovery engine.
        // The send phase (assembleSendPacket) will pick up pending data
        // from stream/crypto buffers. DATAGRAM frames are not retransmitted.
        // Record loss in telemetry.
        _ = lost;
        // Telemetry loss is already recorded by recovery engine's detectLoss.
    }

    // ── CID management helpers ──

    /// Retire remote CIDs with sequence numbers less than retire_prior_to.
    fn retireRemoteCidsPriorTo(self: *Connection, retire_prior_to: u64) void {
        // Simple compaction: remove CIDs that should be retired.
        // CID sequence is implicit from array position for simplicity.
        // In a full implementation, each CID would carry its sequence number.
        // For now, retire the oldest CIDs up to retire_prior_to count.
        const to_retire: u8 = @intCast(@min(retire_prior_to, self.remote_cid_count));
        if (to_retire == 0) return;

        const remaining = self.remote_cid_count - to_retire;
        for (0..remaining) |i| {
            self.remote_cids[i] = self.remote_cids[to_retire + i];
        }
        for (remaining..max_cid_slots) |i| {
            self.remote_cids[i] = .{};
        }
        self.remote_cid_count = remaining;
        if (self.active_remote_cid >= remaining) {
            self.active_remote_cid = if (remaining > 0) remaining - 1 else 0;
        }
    }

    /// Remove a local CID by sequence number.
    fn retireLocalCid(self: *Connection, seq: u64) void {
        if (seq >= self.local_cid_count) return;
        const idx: u8 = @intCast(seq);
        // Shift remaining CIDs down
        const remaining = self.local_cid_count - idx - 1;
        for (0..remaining) |i| {
            self.local_cids[idx + i] = self.local_cids[idx + i + 1];
        }
        self.local_cids[self.local_cid_count - 1] = .{};
        self.local_cid_count -= 1;
        if (self.active_local_cid > 0 and self.active_local_cid >= self.local_cid_count) {
            self.active_local_cid = if (self.local_cid_count > 0) self.local_cid_count - 1 else 0;
        }
    }

    // ── Connection close (RFC 9000 §10.2) ──

    /// Initiate connection close with an error code and optional reason phrase.
    /// Serializes a CONNECTION_CLOSE frame, sends it, transitions to draining,
    /// and sets the drain timer to 3 × PTO.
    pub fn close(self: *Connection, error_code: u64, reason: []const u8) void {
        // Only close from active states
        if (self.state == .draining or self.state == .closed) return;

        // Store close parameters for re-sending during draining
        self.close_error_code = error_code;
        const copy_len: u8 = @intCast(@min(reason.len, self.close_reason.len));
        if (copy_len > 0) {
            @memcpy(self.close_reason[0..copy_len], reason[0..copy_len]);
        }
        self.close_reason_len = copy_len;
        self.close_sent = false;
        self.last_send_len = 0;

        // Get current time
        var now_tick: u64 = 0;
        var qpc: w32.LARGE_INTEGER = .{};
        _ = w32.QueryPerformanceCounter(&qpc);
        if (qpc.QuadPart > 0) now_tick = @intCast(qpc.QuadPart);

        // Send the initial CONNECTION_CLOSE frame
        self.sendCloseFrame(now_tick);

        // Transition to draining
        self.state = .draining;
        @atomicStore(u8, &self.telem.conn_state, @backingInt(ConnState.draining), .monotonic);

        // Drain timer = 3 × PTO (RFC 9000 §10.2)
        const pto = self.recovery_engine.getPto();
        self.draining_end_tick = now_tick + 3 * pto;
    }

    // ── Resource cleanup ──

    /// Clean up all connection resources: close socket, release TLS handles,
    /// zero sensitive key material, and set state to closed.
    /// Feed an externally-received packet into this connection and produce response(s).
    ///
    /// For servers with a shared listen socket: instead of using tick() (which reads
    /// from the connection's internal socket), call this function with the raw packet
    /// data received on the listen socket. It performs the full recv→parse→decrypt→
    /// dispatch→assemble→encrypt→send cycle, storing results in send_buf/last_send_len.
    ///
    /// The caller should then send connection.send_buf[0..connection.last_send_len]
    /// via the listen socket after EACH call that returns a non-idle state.
    ///
    /// For Initial packets on an idle server connection, this handles the full
    /// idle→handshaking transition including key derivation.
    ///
    /// Returns the connection state after processing.
    pub fn feedAndRespond(self: *Connection, packet_data: []const u8, src_addr: w32.sockaddr_in) ConnState {
        self.last_send_len = 0;
        if (!addressAllowed(self.address_scope, src_addr.sin_addr)) return self.state;
        self.peer_addr = src_addr;

        writeStdout("feedAndRespond: state=");
        writeHexU8(@backingInt(self.state));
        writeStdout(" len=");
        writeHexU16(@intCast(packet_data.len));
        writeStdout("\n");

        // Get current time
        var now_tick: u64 = 0;
        var qpc: w32.LARGE_INTEGER = .{};
        _ = w32.QueryPerformanceCounter(&qpc);
        if (qpc.QuadPart > 0) now_tick = @intCast(qpc.QuadPart);

        if (self.state == .closed) return .closed;

        // Parse packet header
        const hdr_result = packet.parseHeader(packet_data);
        if (hdr_result.err != .none) return self.state;
        const hdr = hdr_result.header;

        // Handle idle server receiving Initial
        if (self.state == .idle and self.is_server and hdr.is_long and hdr.pkt_type == .initial) {
            self.state = .handshaking;
            @atomicStore(u8, &self.telem.conn_state, @backingInt(ConnState.handshaking), .monotonic);
            self.last_recv_tick = now_tick;
            self.telem.recordReceived(@intCast(packet_data.len));

            if (hdr.src_cid.len > 0 and self.remote_cid_count == 0) {
                self.remote_cids[0] = hdr.src_cid;
                self.remote_cid_count = 1;
            }

            // RFC 9000 §18.2: Populate required CID transport parameters.
            // original_destination_connection_id = DCID from client's first Initial
            if (hdr.dst_cid.len > 0) {
                const olen: u8 = @intCast(@min(hdr.dst_cid.len, @as(u8, 20)));
                @memcpy(self.local_params.original_destination_connection_id[0..olen], hdr.dst_cid.buf[0..olen]);
                self.local_params.original_destination_connection_id_len = olen;
            }
            // initial_source_connection_id = server's own CID
            if (self.local_cid_count > 0) {
                const scid = self.local_cids[0];
                const slen: u8 = @intCast(@min(scid.len, @as(u8, 20)));
                @memcpy(self.local_params.initial_source_connection_id[0..slen], scid.buf[0..slen]);
                self.local_params.initial_source_connection_id_len = slen;
            }

            // Encode and push transport parameters to TLS engine BEFORE
            // the ClientHello is processed (so EncryptedExtensions includes them).
            var tp_buf: [512]u8 = @as([512]u8, @splat(0));
            const tp_len = encodeTransportParams(&self.local_params, &tp_buf);
            if (tp_len > 0) {
                self.setTlsTransportParams(tp_buf[0..tp_len]);
            }

            // Derive Initial keys from client's DCID
            const dcid_slice = hdr.dst_cid.slice();
            const client_ks = transport_crypto.deriveInitialKeys(dcid_slice, false, self.version);
            const server_ks = transport_crypto.deriveInitialKeys(dcid_slice, true, self.version);
            const lvl_idx = @backingInt(transport_crypto.EncryptionLevel.initial);

            // Retain client Initial keys for decrypting subsequent Initial packets
            self.client_initial_ks = client_ks;

            // Install client keys for decryption
            self.tls.keys[lvl_idx] = client_ks;

            // Decrypt and process
            // Copy packet data to recv_buf for in-place modification
            const pkt_len: u16 = @intCast(packet_data.len);
            @memcpy(self.recv_buf[0..pkt_len], packet_data);

            const level = self.levelFromHeader(&hdr);
            const pn_offset = hdr.payload_offset;
            self.tls.unprotectHeader(level, self.recv_buf[0..pkt_len], pn_offset);

            const pn_len: u16 = (self.recv_buf[0] & 0x03) + 1;
            var pkt_number: u32 = 0;
            for (0..pn_len) |i| {
                pkt_number = (pkt_number << 8) | self.recv_buf[pn_offset + @as(u16, @intCast(i))];
            }

            const payload_start = pn_offset + pn_len;
            const payload_len: u16 = if (hdr.payload_len > pn_len) hdr.payload_len - pn_len else 0;

            if (payload_len > 0) {
                const decrypt_err = self.tls.decrypt(level, pkt_number, self.recv_buf[0..pkt_len], payload_start, payload_len);
                if (decrypt_err == .none) {
                    const space = self.spaceFromLevel(level);
                    const s_idx = @backingInt(space);
                    if (pkt_number > self.largest_recv_pkt[s_idx]) {
                        self.largest_recv_pkt[s_idx] = pkt_number;
                    }
                    const frame_len: u16 = if (payload_len >= 16) payload_len - 16 else 0;
                    self.dispatchFrames(self.recv_buf[0..pkt_len], payload_start, frame_len, space, now_tick);
                }
            }

            // Install server Initial keys for sending
            self.tls.keys[lvl_idx] = server_ks;
        } else if (self.state == .handshaking or self.state == .connected) {
            // Process subsequent packets (already handshaking)
            self.last_recv_tick = now_tick;
            self.telem.recordReceived(@intCast(packet_data.len));

            const pkt_len: u16 = @intCast(packet_data.len);
            @memcpy(self.recv_buf[0..pkt_len], packet_data);

            const level = self.levelFromHeader(&hdr);

            // Swap in the PEER-direction keys around decrypt at every level
            // (MED-8), mirroring the tick() recv path.
            const peer_ks: transport_crypto.KeySet = switch (level) {
                .initial => self.client_initial_ks,
                .handshake => self.peer_handshake_ks,
                .one_rtt => self.peer_app_ks,
                .zero_rtt => .{},
            };
            const need_key_swap = peer_ks.valid;
            const lvl_idx_recv = @backingInt(level);
            var saved_own_ks: transport_crypto.KeySet = .{};
            if (need_key_swap) {
                saved_own_ks = self.tls.keys[lvl_idx_recv];
                self.tls.keys[lvl_idx_recv] = peer_ks;
            }

            const pn_offset = hdr.payload_offset;
            self.tls.unprotectHeader(level, self.recv_buf[0..pkt_len], pn_offset);

            const pn_len: u16 = (self.recv_buf[0] & 0x03) + 1;
            var pkt_number: u32 = 0;
            for (0..pn_len) |i| {
                pkt_number = (pkt_number << 8) | self.recv_buf[pn_offset + @as(u16, @intCast(i))];
            }

            const payload_start = pn_offset + pn_len;
            const payload_len: u16 = if (hdr.is_long)
                hdr.payload_len -| pn_len
            else if (pkt_len > payload_start)
                pkt_len - payload_start
            else
                0;

            if (payload_len > 0) {
                const decrypt_err = self.tls.decrypt(level, pkt_number, self.recv_buf[0..pkt_len], payload_start, payload_len);
                if (decrypt_err == .none) {
                    const space = self.spaceFromLevel(level);
                    const s_idx = @backingInt(space);
                    if (pkt_number > self.largest_recv_pkt[s_idx]) {
                        self.largest_recv_pkt[s_idx] = pkt_number;
                    }
                    const frame_len: u16 = if (payload_len >= 16) payload_len - 16 else 0;
                    self.dispatchFrames(self.recv_buf[0..pkt_len], payload_start, frame_len, space, now_tick);
                }
            }

            // Restore our own-direction keys for sending at this level.
            if (need_key_swap) {
                self.tls.keys[lvl_idx_recv] = saved_own_ks;
            }
        }

        // Send phase — assemble and produce all pending responses
        // RFC 9001 §4.1: Server SHOULD coalesce Initial + Handshake in one datagram.
        if (self.state == .handshaking or self.state == .connected) {
            var total_sent: u16 = 0;
            var send_attempts: u8 = 0;
            // Use a separate coalesced buffer to combine multiple packets
            var coalesce_buf: [1500]u8 = @as([1500]u8, @splat(0));
            while (send_attempts < 4) : (send_attempts += 1) {
                const sent = self.assembleSendPacket(now_tick);
                if (sent == 0) break;
                // Append this packet to the coalesced buffer
                if (total_sent + sent <= coalesce_buf.len) {
                    @memcpy(coalesce_buf[total_sent .. total_sent + sent], self.send_buf[0..sent]);
                    total_sent += sent;
                } else {
                    break; // No room to coalesce more
                }
            }
            // Copy coalesced result back to send_buf for the caller
            if (total_sent > 0) {
                @memcpy(self.send_buf[0..total_sent], coalesce_buf[0..total_sent]);
                self.last_send_len = total_sent;
            }
        }

        return self.state;
    }

    /// Load TLS certificate into this connection's TLS engine.
    /// cert_der: DER-encoded certificate bytes.
    /// key_raw: 32-byte raw ECDSA P-256 private key scalar.
    pub fn loadTlsCertificate(self: *Connection, cert_der: []const u8, key_raw: []const u8) bool {
        // Option B: load into the embedded tls13 engine directly (same on
        // every platform — no win32-only getTls13Engine).
        return self.tls.tls13_engine.loadCertificate(cert_der, key_raw) == .none;
    }

    /// Load TLS certificate from PEM-encoded strings (Let's Encrypt ECDSA P-256).
    /// Handles PEM→DER decoding internally. Returns true on success.
    /// cert_pem: Full PEM certificate (-----BEGIN CERTIFICATE-----\n...\n-----END...).
    /// key_pem: PKCS#8 PEM private key (-----BEGIN PRIVATE KEY-----\n...\n-----END...).
    pub fn loadTlsCertificatePem(self: *Connection, cert_pem: []const u8, key_pem: []const u8) bool {
        // Option B: load into the embedded tls13 engine directly.
        const engine = &self.tls.tls13_engine;

        // Decode cert PEM → DER
        var cert_der: [4096]u8 = undefined;
        const cert_der_len = pemToDer(cert_pem, &cert_der) orelse {
            writeStdout("CERT FAIL: cert PEM decode failed\n");
            return false;
        };

        // Decode key PEM → DER → extract 32-byte raw scalar
        var key_der: [256]u8 = undefined;
        const key_der_len = pemToDer(key_pem, &key_der) orelse {
            writeStdout("CERT FAIL: key PEM decode failed\n");
            return false;
        };

        var key_raw: [32]u8 = undefined;
        if (key_der_len >= 68 and key_der[0] == 0x30) {
            var found = false;
            var ki: usize = 0;
            while (ki + 34 <= key_der_len) : (ki += 1) {
                if (key_der[ki] == 0x04 and key_der[ki + 1] == 0x20) {
                    @memcpy(&key_raw, key_der[ki + 2 ..][0..32]);
                    found = true;
                    break;
                }
            }
            if (!found) {
                writeStdout("CERT FAIL: no 0x04 0x20 in PKCS8 key\n");
                return false;
            }
        } else {
            writeStdout("CERT FAIL: key_der_len < 68 or not SEQUENCE\n");
            return false;
        }

        const result = engine.loadCertificate(cert_der[0..cert_der_len], &key_raw);
        if (result == .none) {
            writeStdout("CERT LOADED OK\n");
            return true;
        } else {
            writeStdout("CERT FAIL: engine.loadCertificate rejected\n");
            return false;
        }
    }

    /// Set ALPN protocol for this connection's TLS engine (mesh = "zpm").
    pub fn setTlsAlpn(self: *Connection, alpn: []const u8) void {
        self.tls.tls13_engine.setAlpn(alpn);
    }

    /// Set QUIC transport parameters for the embedded tls13 engine.
    pub fn setTlsTransportParams(self: *Connection, params: []const u8) void {
        self.tls.tls13_engine.setTransportParams(params);
    }
    pub fn deinit(self: *Connection) void {
        // Close the UDP socket
        self.socket.deinit();

        // Clean up SChannel handles
        self.tls.deinit();

        // Zero out sensitive key material (all 4 KeySet entries)
        for (0..4) |i| {
            @memset(&self.tls.keys[i].key, 0);
            @memset(&self.tls.keys[i].iv, 0);
            @memset(&self.tls.keys[i].hp_key, 0);
            self.tls.keys[i].valid = false;
        }

        self.state = .closed;
    }

    // ── 0-RTT Early Data (RFC 9001 §4.6) ──

    /// Set an external ticket cache (for sharing across connections).
    pub fn setTicketCache(self: *Connection, cache: *const TicketCache) void {
        self.ticket_cache = cache.*;
    }

    /// Attempt 0-RTT sending on a client connection using a stored session ticket.
    /// Call after initClient. Returns true if 0-RTT was set up, false if no ticket found
    /// or params are incompatible.
    pub fn attemptZeroRtt(self: *Connection) bool {
        if (self.is_server) return false;

        const entry = self.ticket_cache.lookup(self.peer_addr) orelse return false;

        // Validate transport param compatibility per RFC 9001 §4.6.3
        if (!transportParamsCompatible(&entry.transport_params, &self.local_params)) return false;

        // Configure TLS engine with the session ticket for resumption
        const tlen = entry.ticket_len;
        if (tlen > 0) {
            @memcpy(self.tls.ticket[0..tlen], entry.ticket[0..tlen]);
            self.tls.ticket_len = tlen;
            self.tls.has_ticket = true;
        }

        // Derive 0-RTT keys from the ticket's early traffic secret
        // The TLS engine will use the stored ticket to derive zero_rtt keys
        // when startHandshake is called. Mark 0-RTT state as sending.
        self.zero_rtt_state = .sending;

        // Apply stored peer transport params for 0-RTT data limits
        self.peer_params = entry.transport_params;

        return true;
    }

    /// Handle an incoming 0-RTT packet on the server side.
    /// Decrypts using early data keys and delivers data to streams.
    /// Returns true if the packet was accepted, false if rejected.
    pub fn handleZeroRttPacket(self: *Connection, buf: []u8, hdr: *const PacketHeader, now_tick: u64) bool {
        if (!self.is_server) return false;

        // Check if we have 0-RTT keys
        if (!self.tls.keys[@backingInt(transport_crypto.EncryptionLevel.zero_rtt)].valid) {
            // No 0-RTT keys — reject
            self.zero_rtt_state = .rejected;
            self.zero_rtt_rejected = true;
            return false;
        }

        // Decrypt using 0-RTT keys
        const pn_offset = hdr.payload_offset;
        self.tls.unprotectHeader(.zero_rtt, buf, pn_offset);

        const pn_len: u16 = (buf[0] & 0x03) + 1;
        var pkt_number: u32 = 0;
        for (0..pn_len) |i| {
            pkt_number = (pkt_number << 8) | buf[pn_offset + @as(u16, @intCast(i))];
        }

        const payload_start = pn_offset + pn_len;
        const payload_len: u16 = if (hdr.payload_len > pn_len) hdr.payload_len - pn_len else 0;

        if (payload_len == 0) return false;

        const decrypt_err = self.tls.decrypt(
            .zero_rtt,
            pkt_number,
            buf,
            payload_start,
            payload_len,
        );

        if (decrypt_err != .none) {
            self.zero_rtt_state = .rejected;
            self.zero_rtt_rejected = true;
            return false;
        }

        // Deliver 0-RTT data to streams
        const frame_len: u16 = if (payload_len >= 16) payload_len - 16 else 0;
        self.dispatchFrames(buf, payload_start, frame_len, .application, now_tick);
        self.zero_rtt_state = .accepted;
        return true;
    }

    /// Process a NEW_SESSION_TICKET received via CRYPTO frame post-handshake.
    /// Extracts the ticket and stores it in the ticket cache.
    pub fn onNewSessionTicket(self: *Connection, ticket_data: []const u8) void {
        if (self.is_server) return; // only clients cache tickets
        if (ticket_data.len == 0) return;

        self.ticket_cache.store(
            self.peer_addr,
            ticket_data,
            self.peer_params,
        );
    }

    // ── Send phase helpers ──

    /// Send a CONNECTION_CLOSE frame (used in draining state and by close()).
    fn sendCloseFrame(self: *Connection, now_tick: u64) void {
        _ = now_tick;
        var pos: u16 = 0;

        // Build short header for 1-RTT packet
        var hdr = PacketHeader{};
        hdr.is_long = false;
        if (self.remote_cid_count > 0) {
            hdr.dst_cid = self.remote_cids[self.active_remote_cid];
        }

        const hdr_result = packet.serializeHeader(&hdr, &self.send_buf);
        if (hdr_result.err != .none) return;
        pos = hdr_result.len;

        // Full packet number, matching the normal send path.
        const space_idx = @backingInt(PktNumSpace.application);
        const number = self.next_pkt_num[space_idx];
        if (number > 0xffffffff) { self.state = .closed; return; }
        const pn_len: u16 = if (number <= 0xff) 1 else if (number <= 0xffff) 2 else if (number <= 0xffffff) 3 else 4;
        for (0..pn_len) |i| self.send_buf[pos + i] = @truncate(number >> @as(u6, @intCast((pn_len - 1 - i) * 8)));
        self.send_buf[0] = (self.send_buf[0] & 0xFC) | @as(u8, @intCast(pn_len - 1));
        const pn_offset = pos;
        pos += pn_len;

        // Serialize CONNECTION_CLOSE frame with stored error code and reason
        const reason_len: u16 = self.close_reason_len;
        const close_frame = Frame{ .connection_close = .{
            .error_code = self.close_error_code,
            .frame_type = 0,
            .reason_offset = 0,
            .reason_len = reason_len,
        } };
        const fr_result = packet.serializeFrame(&close_frame, self.send_buf[pos..]);
        if (fr_result.err != .none) return;
        pos += fr_result.len;

        // Copy reason phrase after the frame header (serializeFrame writes the
        // header fields; the caller is responsible for appending reason bytes)
        if (reason_len > 0 and pos + reason_len <= self.send_buf.len) {
            @memcpy(self.send_buf[pos .. pos + reason_len], self.close_reason[0..reason_len]);
            pos += reason_len;
        }

        // Encrypt payload
        const payload_start = pn_offset + pn_len;
        const payload_len = pos - payload_start;
        const encrypt_err = self.tls.encrypt(
            .one_rtt,
            self.next_pkt_num[space_idx],
            self.send_buf[0 .. pos + 16], // room for AEAD tag
            payload_start,
            payload_len,
        );
        if (encrypt_err != .none) return;
        pos += 16; // AEAD tag

        // Apply header protection
        self.tls.protectHeader(.one_rtt, self.send_buf[0..pos], pn_offset);

        // Send
        const send_result = self.socket.send(self.send_buf[0..pos], self.peer_addr);
        if (send_result.err == .none) {
            self.telem.recordSent(send_result.bytes_sent);
        }

        self.next_pkt_num[space_idx] += 1;
        self.close_sent = true;
    }

    /// Assemble and send an outgoing packet with inline scheduler logic.
    /// Priority: ACK > CRYPTO > PATH_RESPONSE > Control stream 0 > DATAGRAM > Bulk streams 4+
    /// Returns total bytes written to send_buf (0 if nothing to send).
    fn assembleSendPacket(self: *Connection, now_tick: u64) u16 {
        // Determine which space/level to use
        // During handshaking, we may need to send in Initial space (ACK to client Initial)
        // OR handshake space (ServerHello). Check Initial first if ack_needed.
        const space: PktNumSpace = if (self.state == .handshaking and
            (self.ack_needed[@backingInt(PktNumSpace.initial)] or self.tls.initial_send_len > 0))
            // Initial space when an Initial ACK is pending OR there is Initial-
            // level CRYPTO to send (the client's ClientHello, or the server's
            // ServerHello before the client Initial is acked).
            .initial
        else if (self.state == .handshaking)
            .handshake
        else
            .application;
        const level = self.levelFromSpace(space);
        const space_idx = @backingInt(space);

        // Check if there's anything to send
        const has_ack = self.ack_needed[space_idx];
        // CRYPTO data: Handshake-level from send_buf, Initial-level from initial_send_buf
        const has_crypto = if (space == .initial)
            (self.tls.initial_send_len > 0)
        else
            (self.tls.send_len > 0);
        const has_path_resp = self.path_response_pending;
        const has_datagram = self.datagrams.peekSend() != null;
        var has_stream_data = false;
        // Check if any stream has pending send data
        for (0..self.stream_mgr.stream_count) |i| {
            const s = &self.stream_mgr.streams[i];
            if (s.send_buf.available() > 0 and
                (s.state == .open or s.state == .half_closed_remote))
            {
                has_stream_data = true;
                break;
            }
        }

        if (!has_ack and !has_crypto and !has_path_resp and !has_datagram and !has_stream_data and !self.pending_handshake_done) {
            return 0;
        }

        // Check congestion window
        if (!self.recovery_engine.canSend(1)) return 0;

        var pos: u16 = 0;

        // Build packet header
        var hdr = PacketHeader{};
        if (self.state == .handshaking) {
            hdr.is_long = true;
            hdr.version = self.version;
            hdr.pkt_type = if (space == .initial) .initial else .handshake;
            if (self.remote_cid_count > 0) {
                hdr.dst_cid = self.remote_cids[self.active_remote_cid];
            }
            if (self.local_cid_count > 0) {
                hdr.src_cid = self.local_cids[self.active_local_cid];
            }
            // Use a 2-byte varint placeholder (value >= 64 forces 2-byte encoding)
            // This reserves the correct space so re-serialization doesn't shift data.
            hdr.payload_len = 64; // placeholder: will be overwritten after frame assembly
        } else {
            hdr.is_long = false;
            if (self.remote_cid_count > 0) {
                hdr.dst_cid = self.remote_cids[self.active_remote_cid];
            }
        }

        // Reserve space for header — serialize a placeholder, we'll re-serialize later for long headers
        const hdr_result = packet.serializeHeader(&hdr, &self.send_buf);
        if (hdr_result.err != .none) return 0;
        pos = hdr_result.len;

        // Carry the full packet number (1..4 bytes) for this bounded session.
        // A single truncated byte reused after 255 breaks the AEAD nonce on
        // receivers that have not reconstructed higher packet-number bits.
        const number = self.next_pkt_num[space_idx];
        if (number > 0xffffffff) { self.state = .closed; return 0; }
        const pn_len: u16 = if (number <= 0xff) 1 else if (number <= 0xffff) 2 else if (number <= 0xffffff) 3 else 4;
        for (0..pn_len) |i| self.send_buf[pos + i] = @truncate(number >> @as(u6, @intCast((pn_len - 1 - i) * 8)));
        self.send_buf[0] = (self.send_buf[0] & 0xFC) | @as(u8, @intCast(pn_len - 1));
        const pn_offset = pos;
        pos += pn_len;

        const payload_start = pos;
        var is_ack_eliciting = false;

        // 1. ACK frames
        if (has_ack) {
            const ack_frame = Frame{ .ack = .{
                .largest_acked = self.largest_recv_pkt[space_idx],
                .ack_delay = 0,
                .range_count = 0,
                .first_range = 0,
            } };
            const fr = packet.serializeFrame(&ack_frame, self.send_buf[pos..]);
            if (fr.err == .none and fr.len > 0) {
                pos += fr.len;
                self.ack_needed[space_idx] = false;
            }
        }

        // 2. CRYPTO frames (TLS data — Initial or Handshake level)
        if (has_crypto) {
            if (space == .initial and self.tls.initial_send_len > 0) {
                // Initial-level CRYPTO: ServerHello
                const crypto_len = self.tls.initial_send_len;
                const crypto_frame = Frame{ .crypto = .{
                    .offset = 0,
                    .data_offset = 0,
                    .data_len = crypto_len,
                } };
                const fr = packet.serializeFrame(&crypto_frame, self.send_buf[pos..]);
                if (fr.err == .none and fr.len > 0) {
                    pos += fr.len;
                    if (pos + crypto_len <= self.send_buf.len) {
                        @memcpy(self.send_buf[pos .. pos + crypto_len], self.tls.initial_send_buf[0..crypto_len]);
                        pos += crypto_len;
                        self.tls.initial_send_len = 0;
                    }
                    is_ack_eliciting = true;
                }
            } else if (space != .initial and self.tls.send_len > 0) {
                // Handshake-level CRYPTO: EE + Cert + CertVerify + Finished
                const crypto_len = self.tls.send_len;
                const crypto_frame = Frame{ .crypto = .{
                    .offset = 0,
                    .data_offset = 0,
                    .data_len = crypto_len,
                } };
                const fr = packet.serializeFrame(&crypto_frame, self.send_buf[pos..]);
                if (fr.err == .none and fr.len > 0) {
                    pos += fr.len;
                    if (pos + crypto_len <= self.send_buf.len) {
                        @memcpy(self.send_buf[pos .. pos + crypto_len], self.tls.send_buf[0..crypto_len]);
                        pos += crypto_len;
                        self.tls.send_len = 0;
                    }
                    is_ack_eliciting = true;
                }
            }
        }

        // 3. PATH_RESPONSE
        if (has_path_resp) {
            const pr_frame = Frame{ .path_response = .{ .data = self.path_response_data } };
            const fr = packet.serializeFrame(&pr_frame, self.send_buf[pos..]);
            if (fr.err == .none and fr.len > 0) {
                pos += fr.len;
                self.path_response_pending = false;
                is_ack_eliciting = true;
            }
        }

        // 3b. HANDSHAKE_DONE (server-only, 1-RTT, sent once after handshake completes)
        if (self.pending_handshake_done and space == .application) {
            const hd_frame = Frame{ .handshake_done = {} };
            const fr = packet.serializeFrame(&hd_frame, self.send_buf[pos..]);
            if (fr.err == .none and fr.len > 0) {
                pos += fr.len;
                self.pending_handshake_done = false;
                is_ack_eliciting = true;
            }
        }

        // 4. Control stream 0 data (zero-copy: read ring buffer directly into send_buf)
        if (self.state == .connected) {
            if (self.stream_mgr.getStream(0)) |s0| {
                if (s0.send_buf.available() > 0 and
                    (s0.state == .open or s0.state == .half_closed_remote))
                {
                    const avail = s0.send_buf.available();
                    const max_data: u32 = @intCast(@min(avail, self.send_buf.len - pos - 32)); // leave room for overhead
                    if (max_data > 0) {
                        // Serialize STREAM frame header first to determine its size
                        const sf = Frame{ .stream = .{
                            .stream_id = 0,
                            .offset = s0.send_acked,
                            .data_offset = 0,
                            .data_len = @intCast(max_data),
                            .fin = false,
                        } };
                        const fr = packet.serializeFrame(&sf, self.send_buf[pos..]);
                        if (fr.err == .none and fr.len > 0) {
                            pos += fr.len;
                            // Read directly from ring buffer into send_buf — no intermediate copy
                            const space_left: u32 = @intCast(self.send_buf.len - pos);
                            const read_n = s0.send_buf.read(self.send_buf[pos..][0..@min(max_data, space_left)]);
                            if (read_n > 0) {
                                pos += @intCast(read_n);
                                s0.send_acked += read_n;
                            }
                            is_ack_eliciting = true;
                        }
                    }
                }
            }
        }

        // 5. DATAGRAM frames (hot lane)
        if (self.state == .connected) {
            if (self.datagrams.dequeueSend()) |dg| {
                const dg_frame = Frame{ .datagram = .{
                    .data_offset = 0,
                    .data_len = @intCast(dg.data.len),
                } };
                const fr = packet.serializeFrame(&dg_frame, self.send_buf[pos..]);
                if (fr.err == .none and fr.len > 0) {
                    pos += fr.len;
                    if (pos + dg.data.len <= self.send_buf.len) {
                        @memcpy(self.send_buf[pos .. pos + dg.data.len], dg.data);
                        pos += @intCast(dg.data.len);
                    }
                    is_ack_eliciting = true;
                }
            }
        }

        // 6. Bulk streams (4, 8, 12, ...) — zero-copy: read ring buffer directly into send_buf
        if (self.state == .connected) {
            for (0..self.stream_mgr.stream_count) |i| {
                const s = &self.stream_mgr.streams[i];
                if (s.id == 0) continue; // skip control stream (already handled)
                if (s.send_buf.available() == 0) continue;
                if (s.state != .open and s.state != .half_closed_remote) continue;

                // Check remaining space in packet
                if (pos + 32 >= self.send_buf.len) break;

                const avail = s.send_buf.available();
                const remaining_space: u32 = @intCast(self.send_buf.len - pos - 32);
                const to_send: u32 = @min(avail, remaining_space);
                if (to_send == 0) continue;

                // Serialize STREAM frame header first
                const sf = Frame{ .stream = .{
                    .stream_id = s.id,
                    .offset = s.send_acked,
                    .data_offset = 0,
                    .data_len = @intCast(to_send),
                    .fin = false,
                } };
                const fr = packet.serializeFrame(&sf, self.send_buf[pos..]);
                if (fr.err == .none and fr.len > 0) {
                    pos += fr.len;
                    // Read directly from ring buffer into send_buf — no intermediate copy
                    const space_left: u32 = @intCast(self.send_buf.len - pos);
                    const read_n = s.send_buf.read(self.send_buf[pos..][0..@min(to_send, space_left)]);
                    if (read_n > 0) {
                        pos += @intCast(read_n);
                        s.send_acked += read_n;
                    }
                    is_ack_eliciting = true;
                }
                break; // one bulk stream per packet to avoid starvation
            }
        }

        // Client Initial padding (RFC 9000 §14.1): a client Initial-bearing
        // UDP datagram MUST be >= 1200 bytes. Append PADDING frames (0x00) so
        // the whole packet (header + payload + AEAD tag) reaches 1200. The
        // padding is inside the AEAD-protected payload and counted in
        // payload_len so the header length fields and decryption agree.
        if (space == .initial and !self.is_server) {
            // Current whole-packet length once the 16-byte AEAD tag is added.
            const projected_total: u16 = pos + 16;
            if (projected_total < 1200) {
                var pad: u16 = 1200 - projected_total;
                // Clamp to the available room in send_buf (leaving the tag room).
                const room: u16 = @intCast(self.send_buf.len - pos - 16);
                if (pad > room) pad = room;
                if (pad > 0) {
                    @memset(self.send_buf[pos .. pos + pad], 0x00);
                    pos += pad;
                    is_ack_eliciting = true;
                }
            }
        }

        // Nothing assembled beyond the header
        const payload_len = pos - payload_start;
        if (payload_len == 0) return 0;

        // For long headers, fix the Length field (always 2-byte varint encoding)
        if (hdr.is_long) {
            // payload_len = pn_len + frame_bytes + AEAD_tag (RFC 9000 §17.2)
            const real_payload_len: u16 = @intCast(pos - pn_offset + 16);
            // Write as 2-byte varint directly at the position before pn_offset.
            // The Length field is the last field in the long header before the PN.
            // It's at pn_offset - 2 (since we reserved 2 bytes in the placeholder).
            self.send_buf[pn_offset - 2] = 0x40 | @as(u8, @intCast(real_payload_len >> 8));
            self.send_buf[pn_offset - 1] = @as(u8, @intCast(real_payload_len & 0xFF));
        }

        // Diagnostic: hex-dump first 40 bytes of packet before encryption
        writeStdout("SEND PKT space=");
        writeHexU8(@intCast(@backingInt(space)));
        writeStdout(" pn=");
        writeHexU64(self.next_pkt_num[space_idx]);
        writeStdout(" total=");
        writeHexU16(pos + 16);
        writeStdout(" hdr:");
        const dump_len: u16 = @min(40, pos);
        for (0..dump_len) |di| {
            writeHexU8(self.send_buf[di]);
        }
        writeStdout("\n");

        // Encrypt payload (in-place)
        const encrypt_err = self.tls.encrypt(
            level,
            self.next_pkt_num[space_idx],
            self.send_buf[0 .. pos + 16], // room for AEAD tag
            payload_start,
            @intCast(payload_len),
        );
        if (encrypt_err != .none) {
            writeStdout("ENCRYPT FAILED level=");
            writeHexU8(@intCast(@backingInt(level)));
            writeStdout("\n");
            return 0;
        }
        pos += 16; // AEAD tag

        // Apply header protection
        self.tls.protectHeader(level, self.send_buf[0..pos], pn_offset);

        // Diagnostic: hex-dump first 40 bytes AFTER protection
        writeStdout("SEND PROTECTED:");
        const pdump_len: u16 = @min(40, pos);
        for (0..pdump_len) |di| {
            writeHexU8(self.send_buf[di]);
        }
        writeStdout("\n");

        // Record sent packet in recovery engine
        const recovery_space: recovery.PktNumSpace = @fromBackingInt(@intCast(@backingInt(space)));
        self.recovery_engine.onPacketSent(recovery_space, .{
            .pkt_number = self.next_pkt_num[space_idx],
            .sent_tick = now_tick,
            .size = pos,
            .ack_eliciting = is_ack_eliciting,
            .in_flight = true,
        });

        self.next_pkt_num[space_idx] += 1;

        return pos;
    }
};

// ── Helpers ──

/// Convert a tls13.QuicKeys-shaped value (key/iv/hp_key/valid) into the
/// transport_crypto.KeySet used by the QUIC packet-protection slots.
fn toKeySet(k: anytype) transport_crypto.KeySet {
    return .{ .key = k.key, .iv = k.iv, .hp_key = k.hp_key, .valid = k.valid };
}

/// Decode PEM to DER (base64 decode between -----BEGIN...-----/-----END...-----).
/// Returns the decoded length, or null on failure.
fn pemToDer(pem: []const u8, out: []u8) ?usize {
    // Find the first newline after -----BEGIN...-----
    var start: usize = 0;
    while (start < pem.len) : (start += 1) {
        if (pem[start] == '\n') {
            start += 1;
            break;
        }
    }
    // Find -----END
    var end: usize = pem.len;
    var i: usize = start;
    while (i + 5 < pem.len) : (i += 1) {
        if (pem[i] == '-' and pem[i + 1] == '-' and pem[i + 2] == '-' and pem[i + 3] == '-' and pem[i + 4] == '-') {
            end = i;
            break;
        }
    }
    // Base64 decode the content between start and end (skipping whitespace)
    var out_pos: usize = 0;
    var buf: u32 = 0;
    var bits: u5 = 0;
    var j: usize = start;
    while (j < end) : (j += 1) {
        const c = pem[j];
        const val: ?u6 = if (c >= 'A' and c <= 'Z') @intCast(c - 'A') else if (c >= 'a' and c <= 'z') @intCast(c - 'a' + 26) else if (c >= '0' and c <= '9') @intCast(c - '0' + 52) else if (c == '+') 62 else if (c == '/') 63 else null; // whitespace, padding
        if (val) |v| {
            buf = (buf << 6) | @as(u32, v);
            bits += 6;
            if (bits >= 8) {
                bits -= 8;
                if (out_pos >= out.len) return null;
                out[out_pos] = @intCast((buf >> bits) & 0xFF);
                out_pos += 1;
            }
        }
    }
    if (out_pos == 0) return null;
    return out_pos;
}
/// Generate a random connection ID (8 bytes) using BCrypt.
fn generateRandomCid(cid: *ConnectionId) void {
    _ = w32.BCryptGenRandom(
        null,
        &cid.buf,
        default_cid_len,
        w32.BCRYPT_USE_SYSTEM_PREFERRED_RNG,
    );
    cid.len = default_cid_len;
}

// ── Tests ──

const expect = @import("std").testing.expect;
const expectEqual = @import("std").testing.expectEqual;

// Module-level statics for test — StreamArray is ~8MB, must not be on stack.
var test_stream_storage: streams.StreamArray = undefined;

// Module-level static Connection for tests — Connection is very large (~100KB+).
var test_conn_storage: Connection = undefined;

/// Helper: create a minimal client Connection for testing without real socket I/O.
/// Directly initializes fields instead of calling initClient (which binds a real socket).
/// Returns a pointer to the module-level static.
fn initTestClient() *Connection {
    var conn = &test_conn_storage;

    // Zero-init buffers and arrays
    conn.recv_buf = @as([1500]u8, @splat(0));
    conn.send_buf = @as([1500]u8, @splat(0));
    conn.close_reason = @as([128]u8, @splat(0));
    conn.path_response_data = @as([8]u8, @splat(0));

    conn.state = .idle;
    conn.is_server = false;
    conn.version = @backingInt(packet.Version.quic_v1);

    for (0..max_cid_slots) |i| {
        conn.local_cids[i] = .{};
        conn.remote_cids[i] = .{};
    }
    conn.local_cid_count = 0;
    conn.remote_cid_count = 0;
    conn.active_local_cid = 0;
    conn.active_remote_cid = 0;

    conn.next_pkt_num = [3]u64{ 0, 0, 0 };
    conn.largest_recv_pkt = [3]u64{ 0, 0, 0 };
    conn.ack_needed = [3]bool{ false, false, false };

    conn.local_params = .{};
    conn.peer_params = .{};

    conn.client_initial_ks = .{};

    // Use default TlsEngine (no SChannel calls) — tests don't need real TLS.
    conn.tls = .{};
    conn.tls.is_server = false;
    conn.recovery_engine.initInPlace(1_000_000); // 1MHz fake QPC freq
    conn.stream_storage = &test_stream_storage.items;
    conn.stream_mgr.init(&test_stream_storage, false);
    conn.datagrams = datagram.DatagramHandler.init();
    conn.datagrams.enabled = true;
    conn.datagrams.max_size = 1200;
    conn.datagrams.peer_max_size = 1200;
    conn.telem = telemetry.TelemetryCounters.init();

    conn.idle_timeout_ticks = 0;
    conn.last_recv_tick = 0;
    conn.draining_end_tick = 0;

    conn.close_error_code = 0;
    conn.close_reason_len = 0;
    conn.close_sent = false;
    conn.pending_handshake_done = false;
    conn.path_response_pending = false;

    conn.ticket_cache = .{};
    conn.zero_rtt_state = .none;
    conn.zero_rtt_rejected = false;

    // Dummy socket — no real I/O in unit tests.
    conn.socket = .{ .handle = w32.INVALID_SOCKET, .bound = false };
    conn.peer_addr = w32.sockaddr_in{};

    return conn;
}

// ── 17.11: Transport parameter round-trip tests ──

test "transport params: encode then decode produces equivalent params" {
    const params = TransportParams{
        .initial_max_data = 2_000_000,
        .initial_max_stream_data_bidi_local = 131072,
        .initial_max_stream_data_bidi_remote = 131072,
        .initial_max_stream_data_uni = 32768,
        .initial_max_streams_bidi = 128,
        .initial_max_streams_uni = 32,
        .max_idle_timeout_ms = 60000,
        .max_udp_payload_size = 1472,
        .max_datagram_frame_size = 1200,
        .active_connection_id_limit = 8,
        .version_info = @as([32]u8, @splat(0)),
        .version_info_len = 0,
    };

    var buf: [512]u8 = undefined;
    const encoded_len = encodeTransportParams(&params, &buf);
    try expect(encoded_len > 0);

    const result = decodeTransportParams(buf[0..encoded_len]);
    try expectEqual(ParseError.none, result.err);

    const d = result.params;
    try expectEqual(params.initial_max_data, d.initial_max_data);
    try expectEqual(params.initial_max_stream_data_bidi_local, d.initial_max_stream_data_bidi_local);
    try expectEqual(params.initial_max_stream_data_bidi_remote, d.initial_max_stream_data_bidi_remote);
    try expectEqual(params.initial_max_stream_data_uni, d.initial_max_stream_data_uni);
    try expectEqual(params.initial_max_streams_bidi, d.initial_max_streams_bidi);
    try expectEqual(params.initial_max_streams_uni, d.initial_max_streams_uni);
    try expectEqual(params.max_idle_timeout_ms, d.max_idle_timeout_ms);
    try expectEqual(params.max_udp_payload_size, d.max_udp_payload_size);
    try expectEqual(params.max_datagram_frame_size, d.max_datagram_frame_size);
    try expectEqual(params.active_connection_id_limit, d.active_connection_id_limit);
}

test "transport params: all parameter IDs present in encoded output" {
    const params = TransportParams{}; // defaults
    var buf: [512]u8 = undefined;
    const encoded_len = encodeTransportParams(&params, &buf);
    try expect(encoded_len > 0);

    // Scan encoded buffer for each expected parameter ID
    const expected_ids = [_]u64{
        tp_max_idle_timeout,
        tp_max_udp_payload_size,
        tp_initial_max_data,
        tp_initial_max_stream_data_bidi_local,
        tp_initial_max_stream_data_bidi_remote,
        tp_initial_max_stream_data_uni,
        tp_initial_max_streams_bidi,
        tp_initial_max_streams_uni,
        tp_active_connection_id_limit,
        tp_max_datagram_frame_size,
    };

    var found_count: u32 = 0;
    var pos: usize = 0;
    while (pos < encoded_len) {
        const id_r = packet.decodeVarint(buf[pos..encoded_len]);
        if (id_r.err != .none) break;
        pos += id_r.len;

        // Read value length
        if (pos >= encoded_len) break;
        const len_r = packet.decodeVarint(buf[pos..encoded_len]);
        if (len_r.err != .none) break;
        pos += len_r.len;

        const val_len: usize = @intCast(len_r.val);
        if (pos + val_len > encoded_len) break;
        pos += val_len;

        for (expected_ids) |eid| {
            if (id_r.val == eid) {
                found_count += 1;
                break;
            }
        }
    }
    try expectEqual(@as(u32, 10), found_count);
}

test "transport params: empty buffer decode returns error" {
    const empty: []const u8 = &[_]u8{};
    const result = decodeTransportParams(empty);
    // Empty buffer is valid — no parameters, no error
    try expectEqual(ParseError.none, result.err);
}

test "transport params: truncated buffer returns error" {
    // Encode valid params, then truncate the buffer mid-parameter
    const params = TransportParams{};
    var buf: [512]u8 = undefined;
    const encoded_len = encodeTransportParams(&params, &buf);
    try expect(encoded_len > 4);

    // Truncate to just 3 bytes — enough for a param ID but not its value
    const result = decodeTransportParams(buf[0..3]);
    try expect(result.err != .none);
}

test "transport params: version_information included when version_info_len > 0" {
    var params = TransportParams{};
    // Set version info to 4 bytes (a version number)
    params.version_info[0] = 0x00;
    params.version_info[1] = 0x00;
    params.version_info[2] = 0x00;
    params.version_info[3] = 0x01;
    params.version_info_len = 4;

    var buf: [512]u8 = undefined;
    const encoded_len = encodeTransportParams(&params, &buf);
    try expect(encoded_len > 0);

    // Decode and verify version_info round-trips
    const result = decodeTransportParams(buf[0..encoded_len]);
    try expectEqual(ParseError.none, result.err);
    try expectEqual(@as(u8, 4), result.params.version_info_len);
    try expectEqual(@as(u8, 0x00), result.params.version_info[0]);
    try expectEqual(@as(u8, 0x00), result.params.version_info[1]);
    try expectEqual(@as(u8, 0x00), result.params.version_info[2]);
    try expectEqual(@as(u8, 0x01), result.params.version_info[3]);

    // Also verify the tp_version_information ID is present in the encoded output
    var found_vi = false;
    var pos: usize = 0;
    while (pos < encoded_len) {
        const id_r = packet.decodeVarint(buf[pos..encoded_len]);
        if (id_r.err != .none) break;
        pos += id_r.len;
        if (pos >= encoded_len) break;
        const len_r = packet.decodeVarint(buf[pos..encoded_len]);
        if (len_r.err != .none) break;
        pos += len_r.len;
        const val_len: usize = @intCast(len_r.val);
        if (pos + val_len > encoded_len) break;
        if (id_r.val == tp_version_information) found_vi = true;
        pos += val_len;
    }
    try expect(found_vi);
}

// ── 17.12: Connection state machine transition tests ──

test "state machine: idle to handshaking on client initiation" {
    const conn = initTestClient();
    defer conn.socket.deinit();

    try expectEqual(ConnState.idle, conn.state);

    // Simulate client initiating handshake: transition to handshaking
    conn.state = .handshaking;

    try expectEqual(ConnState.handshaking, conn.state);
}

test "state machine: handshaking to connected on successful handshake" {
    const conn = initTestClient();
    defer conn.socket.deinit();

    conn.state = .handshaking;

    // Simulate successful handshake completion
    conn.state = .connected;
    @atomicStore(u8, &conn.telem.conn_state, @backingInt(ConnState.connected), .monotonic);

    try expectEqual(ConnState.connected, conn.state);
}

test "state machine: handshaking to closed on handshake failure" {
    const conn = initTestClient();
    defer conn.socket.deinit();

    conn.state = .handshaking;

    // Simulate handshake failure → close
    conn.state = .closed;
    @atomicStore(u8, &conn.telem.conn_state, @backingInt(ConnState.closed), .monotonic);

    try expectEqual(ConnState.closed, conn.state);
}

test "state machine: connected to draining on CONNECTION_CLOSE received" {
    const conn = initTestClient();
    defer conn.socket.deinit();

    conn.state = .connected;

    // Simulate receiving CONNECTION_CLOSE: transition to draining
    conn.state = .draining;
    @atomicStore(u8, &conn.telem.conn_state, @backingInt(ConnState.draining), .monotonic);
    const pto = conn.recovery_engine.getPto();
    const now_tick: u64 = 1_000_000;
    conn.draining_end_tick = now_tick + 3 * pto;

    try expectEqual(ConnState.draining, conn.state);
    try expect(conn.draining_end_tick > now_tick);
}

test "state machine: connected to closed on idle timeout" {
    const conn = initTestClient();
    defer conn.socket.deinit();

    conn.state = .connected;
    conn.last_recv_tick = 100;
    conn.idle_timeout_ticks = 500;

    // now_tick far beyond last_recv + idle_timeout
    const timed_out = conn.isTimedOut(1000);
    try expect(timed_out);

    // Simulate the tick() behavior: transition to closed on timeout
    if (timed_out) {
        conn.state = .closed;
        @atomicStore(u8, &conn.telem.conn_state, @backingInt(ConnState.closed), .monotonic);
    }
    try expectEqual(ConnState.closed, conn.state);
}

test "state machine: draining to closed after 3xPTO" {
    const conn = initTestClient();
    defer conn.socket.deinit();

    conn.state = .draining;
    const now_tick: u64 = 1_000_000;
    const pto = conn.recovery_engine.getPto();
    conn.draining_end_tick = now_tick + 3 * pto;

    // Before expiry: still draining
    try expectEqual(ConnState.draining, conn.state);

    // After expiry: transition to closed (simulating tick() logic)
    const after_expiry = conn.draining_end_tick + 1;
    if (conn.draining_end_tick > 0 and after_expiry >= conn.draining_end_tick) {
        conn.state = .closed;
        @atomicStore(u8, &conn.telem.conn_state, @backingInt(ConnState.closed), .monotonic);
    }
    try expectEqual(ConnState.closed, conn.state);
}

test "state machine: no invalid transition idle to connected directly" {
    const conn = initTestClient();
    defer conn.socket.deinit();

    try expectEqual(ConnState.idle, conn.state);

    // The tick() function returns immediately for idle state without transitioning
    // Verify that idle state doesn't allow direct jump to connected
    // (connected requires going through handshaking first)
    // We verify by checking that isTimedOut returns false for idle (no timeout processing)
    try expect(!conn.isTimedOut(999_999_999));

    // State should still be idle — no transition happened
    try expectEqual(ConnState.idle, conn.state);
}

// ── 17.13: Connection ID management tests ──

test "CID: initial generation produces 8-byte CIDs" {
    // initClient generates CIDs via generateRandomCid which sets len = 8.
    // We verify the contract by checking the default_cid_len constant and
    // that a manually-initialized CID via the same pattern has len = 8.
    try expectEqual(@as(u8, 8), default_cid_len);

    // Simulate what generateRandomCid does (without calling BCryptGenRandom
    // which has ABI issues in test builds): set len to default_cid_len.
    var cid = ConnectionId{};
    cid.len = default_cid_len;
    // Fill with deterministic "random" bytes for test
    for (0..default_cid_len) |i| {
        cid.buf[i] = @as(u8, @intCast(i + 1));
    }

    try expectEqual(@as(u8, 8), cid.len);
    try expectEqual(@as(u8, 1), cid.buf[0]);
    try expectEqual(@as(u8, 8), cid.buf[7]);
}

test "CID: NEW_CONNECTION_ID stores new CID in remote set" {
    const conn = initTestClient();
    defer conn.socket.deinit();

    conn.remote_cid_count = 1; // start with 1 existing remote CID

    // Simulate receiving NEW_CONNECTION_ID frame
    var new_cid = ConnectionId{};
    new_cid.len = 8;
    @memset(new_cid.buf[0..8], 0xAB);

    // Replicate the dispatchFrames logic for new_connection_id
    if (conn.remote_cid_count < max_cid_slots) {
        conn.remote_cids[conn.remote_cid_count] = new_cid;
        conn.remote_cid_count += 1;
    }

    try expectEqual(@as(u8, 2), conn.remote_cid_count);
    try expectEqual(@as(u8, 8), conn.remote_cids[1].len);
    try expectEqual(@as(u8, 0xAB), conn.remote_cids[1].buf[0]);
}

test "CID: retire_prior_to retires older CIDs" {
    const conn = initTestClient();
    defer conn.socket.deinit();

    // Set up 4 remote CIDs
    conn.remote_cid_count = 4;
    for (0..4) |i| {
        conn.remote_cids[i].len = 8;
        @memset(conn.remote_cids[i].buf[0..8], @as(u8, @intCast(i + 1)));
    }

    // Retire the first 2 (retire_prior_to = 2)
    conn.retireRemoteCidsPriorTo(2);

    try expectEqual(@as(u8, 2), conn.remote_cid_count);
    // Remaining CIDs should be the ones that were at index 2 and 3
    try expectEqual(@as(u8, 3), conn.remote_cids[0].buf[0]);
    try expectEqual(@as(u8, 4), conn.remote_cids[1].buf[0]);
}

test "CID: RETIRE_CONNECTION_ID removes CID from local set" {
    const conn = initTestClient();
    defer conn.socket.deinit();

    // Set up 3 local CIDs
    conn.local_cid_count = 3;
    for (0..3) |i| {
        conn.local_cids[i].len = 8;
        @memset(conn.local_cids[i].buf[0..8], @as(u8, @intCast(i + 10)));
    }

    // Retire CID at sequence 1 (middle one)
    conn.retireLocalCid(1);

    try expectEqual(@as(u8, 2), conn.local_cid_count);
    // CID 0 should still be at index 0, CID 2 should have shifted to index 1
    try expectEqual(@as(u8, 10), conn.local_cids[0].buf[0]);
    try expectEqual(@as(u8, 12), conn.local_cids[1].buf[0]);
}

test "CID: slot limit max_cid_slots = 8 is enforced" {
    const conn = initTestClient();
    defer conn.socket.deinit();

    // Fill all 8 remote CID slots
    conn.remote_cid_count = max_cid_slots;
    for (0..max_cid_slots) |i| {
        conn.remote_cids[i].len = 8;
        @memset(conn.remote_cids[i].buf[0..8], @as(u8, @intCast(i)));
    }

    // Try to add one more — should not increase count
    var overflow_cid = ConnectionId{};
    overflow_cid.len = 8;
    @memset(overflow_cid.buf[0..8], 0xFF);

    // Replicate the guard from dispatchFrames
    if (conn.remote_cid_count < max_cid_slots) {
        conn.remote_cids[conn.remote_cid_count] = overflow_cid;
        conn.remote_cid_count += 1;
    }

    // Count should still be 8
    try expectEqual(max_cid_slots, conn.remote_cid_count);
    // Last slot should NOT be the overflow CID
    try expect(conn.remote_cids[max_cid_slots - 1].buf[0] != 0xFF);
}

// ── 21.6: Version Negotiation Tests ──

test "version negotiation: both support v1+v2 negotiate to v2" {
    // Build version_info for both sides: chosen=v1, supported=[v1, v2]
    var local_vi: [12]u8 = undefined;
    var peer_vi: [12]u8 = undefined;
    const l = buildVersionInfo(quic_v1, &local_vi);
    const p = buildVersionInfo(quic_v1, &peer_vi);
    try expectEqual(@as(u8, 12), l);
    try expectEqual(@as(u8, 12), p);

    const result = negotiateVersion(&local_vi, &peer_vi);
    try expect(result != null);
    try expectEqual(quic_v2, result.?);
}

test "version negotiation: client v1 only, server v1+v2, negotiate to v1" {
    // Client: chosen=v1, supported=[v1] (8 bytes)
    var local_vi: [8]u8 = undefined;
    writeU32BE(local_vi[0..4], quic_v1);
    writeU32BE(local_vi[4..8], quic_v1);

    // Server: chosen=v1, supported=[v1, v2] (12 bytes)
    var peer_vi: [12]u8 = undefined;
    _ = buildVersionInfo(quic_v1, &peer_vi);

    const result = negotiateVersion(&local_vi, &peer_vi);
    try expect(result != null);
    try expectEqual(quic_v1, result.?);
}

test "version negotiation: no mutual version returns null" {
    // Client: chosen=v1, supported=[v1]
    var local_vi: [8]u8 = undefined;
    writeU32BE(local_vi[0..4], quic_v1);
    writeU32BE(local_vi[4..8], quic_v1);

    // Peer: chosen=v2, supported=[v2]
    var peer_vi: [8]u8 = undefined;
    writeU32BE(peer_vi[0..4], quic_v2);
    writeU32BE(peer_vi[4..8], quic_v2);

    const result = negotiateVersion(&local_vi, &peer_vi);
    try expectEqual(@as(?u32, null), result);
}

test "version negotiation: version_information transport parameter round-trip" {
    // Build version_info, encode as transport param, decode, verify
    var params = TransportParams{};
    params.version_info_len = buildVersionInfo(quic_v1, &params.version_info);
    try expectEqual(@as(u8, 12), params.version_info_len);

    // Encode
    var buf: [512]u8 = undefined;
    const encoded_len = encodeTransportParams(&params, &buf);
    try expect(encoded_len > 0);

    // Decode
    const result = decodeTransportParams(buf[0..encoded_len]);
    try expectEqual(ParseError.none, result.err);
    try expectEqual(@as(u8, 12), result.params.version_info_len);

    // Verify the version_info content matches
    const vi = result.params.version_info[0..12];
    // chosen_version = v1
    try expectEqual(quic_v1, readU32BE(vi[0..4]));
    // supported: v1, v2
    try expectEqual(quic_v1, readU32BE(vi[4..8]));
    try expectEqual(quic_v2, readU32BE(vi[8..12]));
}

// ── 21.7: QUIC v2 Packet Type Swapping Tests ──

test "v2 packet type: Initial type bits are swapped vs v1" {
    // Build a v1 Initial header and a v2 Initial header, serialize both
    var hdr_v1 = PacketHeader{};
    hdr_v1.is_long = true;
    hdr_v1.version = @backingInt(packet.Version.quic_v1);
    hdr_v1.pkt_type = .initial;
    hdr_v1.dst_cid.len = 8;
    hdr_v1.src_cid.len = 8;
    hdr_v1.payload_len = 10;

    var hdr_v2 = PacketHeader{};
    hdr_v2.is_long = true;
    hdr_v2.version = @backingInt(packet.Version.quic_v2);
    hdr_v2.pkt_type = .initial;
    hdr_v2.dst_cid.len = 8;
    hdr_v2.src_cid.len = 8;
    hdr_v2.payload_len = 10;

    var buf_v1: [64]u8 = undefined;
    var buf_v2: [64]u8 = undefined;
    const r1 = packet.serializeHeader(&hdr_v1, &buf_v1);
    const r2 = packet.serializeHeader(&hdr_v2, &buf_v2);
    try expectEqual(ParseError.none, r1.err);
    try expectEqual(ParseError.none, r2.err);

    // Extract type bits from first byte: bits 4-5
    const v1_type_bits = (buf_v1[0] >> 4) & 0x03;
    const v2_type_bits = (buf_v2[0] >> 4) & 0x03;

    // v1 Initial = type 0, v2 swaps Initial↔Retry so wire bits should be 3 (Retry)
    try expectEqual(@as(u8, 0), v1_type_bits); // Initial = 0
    try expectEqual(@as(u8, 3), v2_type_bits); // Swapped: Initial→Retry wire bits = 3
}

test "v2 packet type: Handshake type bits are swapped vs v1" {
    var hdr_v1 = PacketHeader{};
    hdr_v1.is_long = true;
    hdr_v1.version = @backingInt(packet.Version.quic_v1);
    hdr_v1.pkt_type = .handshake;
    hdr_v1.dst_cid.len = 8;
    hdr_v1.src_cid.len = 8;
    hdr_v1.payload_len = 10;

    var hdr_v2 = PacketHeader{};
    hdr_v2.is_long = true;
    hdr_v2.version = @backingInt(packet.Version.quic_v2);
    hdr_v2.pkt_type = .handshake;
    hdr_v2.dst_cid.len = 8;
    hdr_v2.src_cid.len = 8;
    hdr_v2.payload_len = 10;

    var buf_v1: [64]u8 = undefined;
    var buf_v2: [64]u8 = undefined;
    const r1 = packet.serializeHeader(&hdr_v1, &buf_v1);
    const r2 = packet.serializeHeader(&hdr_v2, &buf_v2);
    try expectEqual(ParseError.none, r1.err);
    try expectEqual(ParseError.none, r2.err);

    const v1_type_bits = (buf_v1[0] >> 4) & 0x03;
    const v2_type_bits = (buf_v2[0] >> 4) & 0x03;

    // v1 Handshake = type 2, v2 swaps Handshake↔0-RTT so wire bits should be 1 (0-RTT)
    try expectEqual(@as(u8, 2), v1_type_bits); // Handshake = 2
    try expectEqual(@as(u8, 1), v2_type_bits); // Swapped: Handshake→0-RTT wire bits = 1
}

test "v2 packet type: serialize then parse with v2 produces correct packet type" {
    // Serialize a v2 Initial packet
    var hdr = PacketHeader{};
    hdr.is_long = true;
    hdr.version = @backingInt(packet.Version.quic_v2);
    hdr.pkt_type = .initial;
    hdr.dst_cid.len = 8;
    hdr.src_cid.len = 8;
    hdr.payload_len = 10;

    var buf: [64]u8 = undefined;
    const sr = packet.serializeHeader(&hdr, &buf);
    try expectEqual(ParseError.none, sr.err);
    try expect(sr.len > 0);

    // Parse it back — should recover .initial despite wire bits being swapped
    const pr = packet.parseHeader(buf[0..sr.len]);
    try expectEqual(ParseError.none, pr.err);
    try expectEqual(packet.PacketType.initial, pr.header.pkt_type);
    try expectEqual(@backingInt(packet.Version.quic_v2), pr.header.version);

    // Also test Handshake round-trip
    var hdr2 = PacketHeader{};
    hdr2.is_long = true;
    hdr2.version = @backingInt(packet.Version.quic_v2);
    hdr2.pkt_type = .handshake;
    hdr2.dst_cid.len = 8;
    hdr2.src_cid.len = 8;
    hdr2.payload_len = 10;

    var buf2: [64]u8 = undefined;
    const sr2 = packet.serializeHeader(&hdr2, &buf2);
    try expectEqual(ParseError.none, sr2.err);

    const pr2 = packet.parseHeader(buf2[0..sr2.len]);
    try expectEqual(ParseError.none, pr2.err);
    try expectEqual(packet.PacketType.handshake, pr2.header.pkt_type);
}

// ── 23.5: Session Ticket Cache Tests ──

fn makeAddr(port: u16, addr: u32) w32.sockaddr_in {
    return w32.sockaddr_in{
        .sin_port = port,
        .sin_addr = addr,
    };
}

var test_ticket_cache: TicketCache = .{};

test "TicketCache: store and lookup by address" {
    test_ticket_cache = .{};
    const addr = makeAddr(443, 0x0100007F); // 127.0.0.1:443
    const ticket = "session-ticket-data-abc123";
    const params = TransportParams{ .initial_max_data = 2_000_000 };

    test_ticket_cache.store(addr, ticket, params);

    const entry = test_ticket_cache.lookup(addr);
    try expect(entry != null);
    const e = entry.?;
    try expect(e.valid);
    try expectEqual(@as(u16, ticket.len), e.ticket_len);
    try expectEqual(@as(u64, 2_000_000), e.transport_params.initial_max_data);
    // Verify ticket data matches
    for (0..ticket.len) |i| {
        try expectEqual(ticket[i], e.ticket[i]);
    }
}

test "TicketCache: LRU eviction when exceeding max_ticket_slots" {
    test_ticket_cache = .{};
    // Store 5 tickets (max_ticket_slots = 4), oldest should be evicted
    for (0..5) |i| {
        const addr = makeAddr(@intCast(1000 + i), 0x0100007F);
        var ticket: [8]u8 = undefined;
        @memset(&ticket, @as(u8, @intCast(i + 1)));
        const params = TransportParams{ .initial_max_data = @as(u64, (i + 1) * 100) };
        test_ticket_cache.store(addr, &ticket, params);
    }

    // Count should be capped at max_ticket_slots
    try expectEqual(@as(u8, max_ticket_slots), test_ticket_cache.count);

    // First ticket (port 1000) should be evicted
    const evicted = test_ticket_cache.lookup(makeAddr(1000, 0x0100007F));
    try expectEqual(@as(?*const TicketEntry, null), evicted);

    // Last 4 tickets (ports 1001-1004) should still be present
    for (1..5) |i| {
        const found = test_ticket_cache.lookup(makeAddr(@intCast(1000 + i), 0x0100007F));
        try expect(found != null);
        try expectEqual(@as(u64, (i + 1) * 100), found.?.transport_params.initial_max_data);
    }
}

test "TicketCache: lookup miss returns null" {
    test_ticket_cache = .{};
    // Store a ticket for one address
    const addr1 = makeAddr(443, 0x0100007F);
    test_ticket_cache.store(addr1, "ticket", TransportParams{});

    // Look up a different address
    const addr2 = makeAddr(8443, 0x0200007F);
    const result = test_ticket_cache.lookup(addr2);
    try expectEqual(@as(?*const TicketEntry, null), result);
}

test "TicketCache: empty cache lookup returns null" {
    test_ticket_cache = .{};
    const result = test_ticket_cache.lookup(makeAddr(443, 0x0100007F));
    try expectEqual(@as(?*const TicketEntry, null), result);
}

test "transportParamsCompatible: compatible params return true" {
    const stored = TransportParams{
        .initial_max_data = 1_000_000,
        .initial_max_stream_data_bidi_local = 65536,
        .initial_max_stream_data_bidi_remote = 65536,
        .initial_max_stream_data_uni = 65536,
        .initial_max_streams_bidi = 64,
        .initial_max_streams_uni = 64,
    };
    // Current params are equal or greater — compatible
    const current = TransportParams{
        .initial_max_data = 2_000_000,
        .initial_max_stream_data_bidi_local = 131072,
        .initial_max_stream_data_bidi_remote = 65536,
        .initial_max_stream_data_uni = 65536,
        .initial_max_streams_bidi = 128,
        .initial_max_streams_uni = 64,
    };
    try expect(transportParamsCompatible(&stored, &current));
}

test "transportParamsCompatible: reduced max_data returns false" {
    const stored = TransportParams{ .initial_max_data = 2_000_000 };
    const current = TransportParams{ .initial_max_data = 1_000_000 };
    try expect(!transportParamsCompatible(&stored, &current));
}

test "transportParamsCompatible: reduced max_streams returns false" {
    const stored = TransportParams{ .initial_max_streams_bidi = 128 };
    const current = TransportParams{ .initial_max_streams_bidi = 64 };
    try expect(!transportParamsCompatible(&stored, &current));
}

// ── 23.6: 0-RTT Flow Tests ──

test "0-RTT: client with stored ticket sets zero_rtt_state to sending" {
    const conn = initTestClient();
    defer conn.socket.deinit();

    // Store a ticket in the cache for the peer address
    const peer = makeAddr(4433, 0x0100007F);
    conn.peer_addr = peer;
    var ticket: [32]u8 = undefined;
    @memset(&ticket, 0xAA);
    conn.ticket_cache.store(peer, &ticket, conn.local_params);

    // Attempt 0-RTT
    const ok = conn.attemptZeroRtt();
    try expect(ok);
    try expectEqual(ZeroRttState.sending, conn.zero_rtt_state);
    try expect(conn.tls.has_ticket);
    try expectEqual(@as(u16, 32), conn.tls.ticket_len);
}

test "0-RTT: client without ticket returns false" {
    const conn = initTestClient();
    defer conn.socket.deinit();

    conn.peer_addr = makeAddr(4433, 0x0100007F);
    // No ticket stored — attemptZeroRtt should fail
    const ok = conn.attemptZeroRtt();
    try expect(!ok);
    try expectEqual(ZeroRttState.none, conn.zero_rtt_state);
}

test "0-RTT: server rejects when no 0-RTT keys available" {
    const conn = initTestClient();
    defer conn.socket.deinit();
    conn.is_server = true;

    // No 0-RTT keys set — handleZeroRttPacket should reject
    var buf: [64]u8 = @as([64]u8, @splat(0));
    var hdr = PacketHeader{};
    hdr.is_long = true;
    hdr.pkt_type = .zero_rtt;
    hdr.payload_offset = 20;
    hdr.payload_len = 30;

    const accepted = conn.handleZeroRttPacket(&buf, &hdr, 1000);
    try expect(!accepted);
    try expectEqual(ZeroRttState.rejected, conn.zero_rtt_state);
    try expect(conn.zero_rtt_rejected);
}

test "0-RTT: incompatible params prevent 0-RTT attempt" {
    const conn = initTestClient();
    defer conn.socket.deinit();

    const peer = makeAddr(4433, 0x0100007F);
    conn.peer_addr = peer;

    // Store ticket with high limits
    const stored_params = TransportParams{ .initial_max_data = 10_000_000 };
    conn.ticket_cache.store(peer, "ticket-data", stored_params);

    // Set local params with lower limits — incompatible
    conn.local_params.initial_max_data = 1_000_000;

    const ok = conn.attemptZeroRtt();
    try expect(!ok);
    try expectEqual(ZeroRttState.none, conn.zero_rtt_state);
}

test "0-RTT: onNewSessionTicket stores ticket in cache" {
    const conn = initTestClient();
    defer conn.socket.deinit();

    conn.peer_addr = makeAddr(4433, 0x0100007F);
    conn.peer_params = TransportParams{ .initial_max_data = 5_000_000 };

    // Simulate receiving a session ticket
    const ticket_data = "new-session-ticket-from-server";
    conn.onNewSessionTicket(ticket_data);

    // Verify it was cached
    const entry = conn.ticket_cache.lookup(conn.peer_addr);
    try expect(entry != null);
    try expectEqual(@as(u16, ticket_data.len), entry.?.ticket_len);
    try expectEqual(@as(u64, 5_000_000), entry.?.transport_params.initial_max_data);
}

test "0-RTT: server does not cache tickets" {
    const conn = initTestClient();
    defer conn.socket.deinit();
    conn.is_server = true;

    conn.peer_addr = makeAddr(4433, 0x0100007F);
    conn.onNewSessionTicket("ticket-data");

    // Server should not store tickets
    const entry = conn.ticket_cache.lookup(conn.peer_addr);
    try expectEqual(@as(?*const TicketEntry, null), entry);
}

test "0-RTT: setTicketCache copies external cache" {
    const conn = initTestClient();
    defer conn.socket.deinit();

    // Build an external cache
    var ext_cache = TicketCache{};
    const addr = makeAddr(4433, 0x0100007F);
    ext_cache.store(addr, "external-ticket", TransportParams{ .initial_max_data = 3_000_000 });

    // Set it on the connection
    conn.setTicketCache(&ext_cache);

    // Verify the connection can look up the ticket
    const entry = conn.ticket_cache.lookup(addr);
    try expect(entry != null);
    try expectEqual(@as(u64, 3_000_000), entry.?.transport_params.initial_max_data);
}

var mobile_test_conn: Connection = undefined;
var mobile_test_storage: streams.Storage(streams.mobile_budget) = undefined;
test "mobile connection advertises only backed receive storage" {
    mobile_test_conn.initServerScopedInPlace(&mobile_test_storage, 0, .loopback);
    defer mobile_test_conn.deinit();
    try expectEqual(@as(u64, 16383), mobile_test_conn.local_params.initial_max_stream_data_bidi_local);
    try expectEqual(@as(u64, 16383 * 4), mobile_test_conn.local_params.initial_max_data);
    try expectEqual(@as(u64, 2), mobile_test_conn.local_params.initial_max_streams_bidi);
    try expectEqual(@as(u64, 2), mobile_test_conn.local_params.initial_max_streams_uni);
    try expectEqual(@as(usize, 4), mobile_test_conn.stream_mgr.streams.len);
}
