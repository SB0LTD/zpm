// Official @zpm/ package map — canonical source of truth for all packages.
//
// This comptime data structure defines every official package's metadata:
// scope, name, version, layer, platform, system libraries, and zpm dependencies.
//
// Requirements: 19.1, 19.2, 19.3

const manifest = @import("manifest.sig");
const Platform = manifest.Platform;

pub const OfficialPackage = struct {
    scope: []const u8,
    name: []const u8,
    version: []const u8,
    layer: u2,
    platform: Platform,
    system_libraries: []const []const u8,
    zpm_dependencies: []const []const u8,
    description: []const u8,
    source: []const u8,
};

pub const packages = [_]OfficialPackage{
    .{ .scope = "zpm", .name = "mesh-history", .version = "0.1.0", .layer = 0, .platform = .any, .system_libraries = &.{}, .zpm_dependencies = &.{}, .description = "Signed bounded event chains, checkpoint compaction and atomic cursor/state images", .source = "src/core/mesh_history.sig" },
    .{ .scope = "zpm", .name = "mesh-sync", .version = "0.1.0", .layer = 0, .platform = .any, .system_libraries = &.{}, .zpm_dependencies = &.{"mesh-history"}, .description = "Bounded gap detection and signed snapshot catch-up protocol", .source = "src/core/mesh_sync.sig" },
    .{ .scope = "zpm", .name = "fixed-journal", .version = "0.1.0", .layer = 1, .platform = .windows, .system_libraries = &.{"kernel32"}, .zpm_dependencies = &.{"win32"}, .description = "Bounded atomic flushed file replacement", .source = "src/platform/fixed_journal.sig" },
    .{ .scope = "zpm", .name = "mesh-file", .version = "0.1.0", .layer = 1, .platform = .windows, .system_libraries = &.{"kernel32"}, .zpm_dependencies = &.{"fixed-journal"}, .description = "Atomic file backend for durable mesh streams", .source = "src/platform/mesh_file.sig" },
    .{ .scope = "zpm", .name = "mesh-overlay", .version = "0.1.0", .layer = 0, .platform = .any, .system_libraries = &.{}, .zpm_dependencies = &.{}, .description = "Bounded signed membership, replay windows and opaque gossip cache", .source = "src/core/mesh_overlay.sig" },
    .{ .scope = "zpm", .name = "tls13", .version = "0.1.0", .layer = 1, .platform = .any, .system_libraries = &.{}, .zpm_dependencies = &.{}, .description = "Pure Sig TLS 1.3 handshake engine", .source = "src/transport/tls13.sig" },
    .{ .scope = "zpm", .name = "crypto-stream", .version = "0.1.0", .layer = 1, .platform = .any, .system_libraries = &.{}, .zpm_dependencies = &.{}, .description = "Bounded QUIC CRYPTO stream reassembly", .source = "src/transport/crypto_stream.sig" },
    .{ .scope = "zpm", .name = "mesh-transport", .version = "0.1.0", .layer = 1, .platform = .windows, .system_libraries = &.{ "ws2_32", "bcrypt", "secur32", "kernel32" }, .zpm_dependencies = &.{ "conn", "streams", "datagram", "packet", "win32" }, .description = "Pinned channel-bound peer authentication over QUIC", .source = "src/transport/mesh_transport.sig" },
    .{ .scope = "zpm", .name = "mesh-network", .version = "0.1.0", .layer = 1, .platform = .windows, .system_libraries = &.{ "ws2_32", "bcrypt", "secur32", "kernel32" }, .zpm_dependencies = &.{ "mesh-overlay", "mesh-transport", "conn", "streams", "udp", "win32" }, .description = "Bounded multi-peer discovery, QUIC connection pool and gossip routing", .source = "src/transport/mesh_network.sig" },
    .{ .scope = "zpm", .name = "db-stream", .version = "0.1.0", .layer = 1, .platform = .any, .system_libraries = &.{}, .zpm_dependencies = &.{}, .description = "Caller-owned protocol sessions over fragmented byte streams", .source = "src/db/stream_server.sig" },
    .{ .scope = "zpm", .name = "sb0-stream", .version = "0.1.0", .layer = 1, .platform = .any, .system_libraries = &.{}, .zpm_dependencies = &.{}, .description = "Native consolidated SB0 delegated-channel and kernel UART I/O", .source = "src/platform/sb0_stream.sig" },
    .{ .scope = "zpm", .name = "durable-log", .version = "0.1.0", .layer = 0, .platform = .any, .system_libraries = &.{}, .zpm_dependencies = &.{}, .description = "Checksummed committed write-ahead records and bounded recovery", .source = "src/db/durable_log.sig" },
    .{ .scope = "zpm", .name = "scram", .version = "0.1.0", .layer = 0, .platform = .any, .system_libraries = &.{}, .zpm_dependencies = &.{}, .description = "Allocator-free SCRAM-SHA-256 server authentication", .source = "src/db/scram.sig" },
    .{ .scope = "zpm", .name = "db-file", .version = "0.1.0", .layer = 1, .platform = .any, .system_libraries = &.{}, .zpm_dependencies = &.{}, .description = "Single-writer Windows/Linux/macOS durable files and atomic snapshot replacement", .source = "src/platform/db_file.sig" },
    .{ .scope = "zpm", .name = "entropy", .version = "0.1.0", .layer = 1, .platform = .any, .system_libraries = &.{}, .zpm_dependencies = &.{}, .description = "Caller-buffer native cryptographic entropy on Windows, Linux and macOS", .source = "src/platform/entropy.sig" },
    .{ .scope = "zpm", .name = "db-store", .version = "0.1.0", .layer = 0, .platform = .any, .system_libraries = &.{}, .zpm_dependencies = &.{"sql"}, .description = "Caller-owned optimistic transaction snapshots and durable commit hooks", .source = "src/db/store.sig" },
    .{ .scope = "zpm", .name = "postgres", .version = "0.1.0", .layer = 1, .platform = .any, .system_libraries = &.{}, .zpm_dependencies = &.{ "sql", "db-store", "scram" }, .description = "Bounded PostgreSQL v3 wire sessions and prepared portals", .source = "src/db/postgres.sig" },
    .{ .scope = "zpm", .name = "mysql", .version = "0.1.0", .layer = 1, .platform = .any, .system_libraries = &.{}, .zpm_dependencies = &.{ "sql", "db-store" }, .description = "Bounded MySQL protocol 10 wire sessions", .source = "src/db/mysql.sig" },
    .{ .scope = "zpm", .name = "tds", .version = "0.1.0", .layer = 1, .platform = .any, .system_libraries = &.{}, .zpm_dependencies = &.{ "sql", "db-store" }, .description = "Bounded SQL Server TDS 7.x wire sessions", .source = "src/db/tds.sig" },
    .{ .scope = "zpm", .name = "tcp-server", .version = "0.1.0", .layer = 1, .platform = .any, .system_libraries = &.{}, .zpm_dependencies = &.{}, .description = "Nonblocking caller-buffer TCP server primitives for Windows, Linux and macOS", .source = "src/platform/tcp_server.sig" },
    .{
        .scope = "zpm",
        .name = "sql",
        .version = "0.1.0",
        .layer = 0,
        .platform = .any,
        .system_libraries = &.{},
        .zpm_dependencies = &.{},
        .description = "Bounded allocator-free in-memory SQL with caller-owned storage",
        .source = "src/core/sql.sig",
    },
    // ── Layer 0: Core ──
    .{
        .scope = "zpm",
        .name = "math",
        .version = "0.1.0",
        .layer = 0,
        .platform = .any,
        .system_libraries = &.{},
        .zpm_dependencies = &.{},
        .description = "Sin/cos approximations, lerp, interpolation, pure math",
        .source = "src/core/math.sig",
    },
    .{
        .scope = "zpm",
        .name = "json",
        .version = "0.1.0",
        .layer = 0,
        .platform = .any,
        .system_libraries = &.{},
        .zpm_dependencies = &.{},
        .description = "Minimal JSON parser",
        .source = "src/core/json.sig",
    },
    .{
        .scope = "zpm",
        .name = "core",
        .version = "0.1.0",
        .layer = 0,
        .platform = .any,
        .system_libraries = &.{},
        .zpm_dependencies = &.{ "math", "json" },
        .description = "Core data types, storage, and logic",
        .source = "src/core/root.sig",
    },
    .{
        .scope = "zpm",
        .name = "ai-core",
        .version = "0.1.0",
        .layer = 0,
        .platform = .any,
        .system_libraries = &.{},
        .zpm_dependencies = &.{},
        .description = "Caller-owned arenas, tensor bounds, AI job scheduling, device interfaces, and copy-on-write pages",
        .source = "src/core/ai_core.sig",
    },
    .{
        .scope = "zpm",
        .name = "model-observability",
        .version = "0.1.0",
        .layer = 0,
        .platform = .any,
        .system_libraries = &.{},
        .zpm_dependencies = &.{},
        .description = "Fixed-capacity multimodal model and device trace with replay cursors and latency histograms",
        .source = "src/core/model_observability.sig",
    },
    .{
        .scope = "zpm",
        .name = "multimodal-now",
        .version = "0.1.0",
        .layer = 0,
        .platform = .any,
        .system_libraries = &.{},
        .zpm_dependencies = &.{},
        .description = "Schema-bound confidence/freshness fusion with Matryoshka compute budgets",
        .source = "src/core/multimodal_now.sig",
    },
    // ── Layer 1: Platform ──
    .{
        .scope = "zpm",
        .name = "win32",
        .version = "0.1.0",
        .layer = 1,
        .platform = .windows,
        .system_libraries = &.{"kernel32"},
        .zpm_dependencies = &.{},
        .description = "Hand-written Win32 type/constant/extern bindings",
        .source = "src/platform/win32.sig",
    },
    .{
        .scope = "zpm",
        .name = "gl",
        .version = "0.1.0",
        .layer = 1,
        .platform = .windows,
        .system_libraries = &.{"opengl32"},
        .zpm_dependencies = &.{},
        .description = "OpenGL 1.x constants and function externs",
        .source = "src/platform/gl.sig",
    },
    .{
        .scope = "zpm",
        .name = "window",
        .version = "0.1.0",
        .layer = 1,
        .platform = .windows,
        .system_libraries = &.{ "kernel32", "gdi32", "user32", "shell32" },
        .zpm_dependencies = &.{ "win32", "gl" },
        .description = "Borderless WS_POPUP window creation and management",
        .source = "src/platform/window.sig",
    },
    .{
        .scope = "zpm",
        .name = "timer",
        .version = "0.1.0",
        .layer = 1,
        .platform = .windows,
        .system_libraries = &.{"kernel32"},
        .zpm_dependencies = &.{"win32"},
        .description = "High-precision timer via QueryPerformanceCounter",
        .source = "src/platform/timer.sig",
    },
    .{
        .scope = "zpm",
        .name = "seqlock",
        .version = "0.1.0",
        .layer = 1,
        .platform = .windows,
        .system_libraries = &.{"kernel32"},
        .zpm_dependencies = &.{"win32"},
        .description = "Sequence lock for lock-free concurrent reads",
        .source = "src/platform/seqlock.sig",
    },
    .{
        .scope = "zpm",
        .name = "crypto",
        .version = "0.1.0",
        .layer = 1,
        .platform = .windows,
        .system_libraries = &.{ "bcrypt", "kernel32" },
        .zpm_dependencies = &.{"win32"},
        .description = "HMAC-SHA256 via BCrypt",
        .source = "src/platform/crypto.sig",
    },
    .{
        .scope = "zpm",
        .name = "file-io",
        .version = "0.1.0",
        .layer = 1,
        .platform = .windows,
        .system_libraries = &.{"kernel32"},
        .zpm_dependencies = &.{"win32"},
        .description = "File I/O via Win32 CreateFile/ReadFile/WriteFile",
        .source = "src/platform/file.sig",
    },
    .{
        .scope = "zpm",
        .name = "threading",
        .version = "0.1.0",
        .layer = 1,
        .platform = .windows,
        .system_libraries = &.{"kernel32"},
        .zpm_dependencies = &.{"win32"},
        .description = "Thread pool and worker management",
        .source = "src/platform/thread/run.sig",
    },
    .{
        .scope = "zpm",
        .name = "logging",
        .version = "0.1.0",
        .layer = 1,
        .platform = .windows,
        .system_libraries = &.{"kernel32"},
        .zpm_dependencies = &.{ "win32", "core" },
        .description = "Logging subsystem",
        .source = "src/platform/log/run.sig",
    },
    .{
        .scope = "zpm",
        .name = "input",
        .version = "0.1.0",
        .layer = 1,
        .platform = .windows,
        .system_libraries = &.{"user32"},
        .zpm_dependencies = &.{ "win32", "gl", "logging", "core" },
        .description = "Keyboard and mouse input handling",
        .source = "src/platform/input/run.sig",
    },
    .{
        .scope = "zpm",
        .name = "png",
        .version = "0.1.0",
        .layer = 1,
        .platform = .windows,
        .system_libraries = &.{ "kernel32", "opengl32" },
        .zpm_dependencies = &.{ "win32", "gl", "logging" },
        .description = "PNG encoder with deflate compression",
        .source = "src/platform/png/encode.sig",
    },
    .{
        .scope = "zpm",
        .name = "screenshot",
        .version = "0.1.0",
        .layer = 1,
        .platform = .windows,
        .system_libraries = &.{},
        .zpm_dependencies = &.{"png"},
        .description = "GL framebuffer capture",
        .source = "src/platform/screenshot.sig",
    },
    .{
        .scope = "zpm",
        .name = "mcp",
        .version = "0.1.0",
        .layer = 1,
        .platform = .windows,
        .system_libraries = &.{ "ws2_32", "kernel32" },
        .zpm_dependencies = &.{ "win32", "json", "core", "seqlock", "logging", "png" },
        .description = "Embedded MCP server on 127.0.0.1:3001",
        .source = "src/platform/mcp/run.sig",
    },
    .{
        .scope = "zpm",
        .name = "platform",
        .version = "0.1.0",
        .layer = 1,
        .platform = .windows,
        .system_libraries = &.{ "kernel32", "gdi32", "user32", "shell32", "opengl32", "bcrypt", "ws2_32" },
        .zpm_dependencies = &.{ "core", "win32", "gl", "window", "input", "timer", "threading", "crypto", "file-io", "seqlock", "screenshot", "logging", "png", "mcp" },
        .description = "Coarse-grained re-export of all platform subsystems",
        .source = "src/platform/root.sig",
    },
    // ── Layer 1: Transport ──
    .{
        .scope = "zpm",
        .name = "udp",
        .version = "0.1.0",
        .layer = 1,
        .platform = .windows,
        .system_libraries = &.{ "ws2_32", "kernel32" },
        .zpm_dependencies = &.{"win32"},
        .description = "Win32 UDP socket I/O (non-blocking send/receive via Winsock2)",
        .source = "src/transport/udp.sig",
    },
    .{
        .scope = "zpm",
        .name = "packet",
        .version = "0.1.0",
        .layer = 1,
        .platform = .any,
        .system_libraries = &.{},
        .zpm_dependencies = &.{},
        .description = "QUIC packet parsing and serialization (RFC 9000)",
        .source = "src/transport/packet.sig",
    },
    .{
        .scope = "zpm",
        .name = "transport-crypto",
        .version = "0.1.0",
        .layer = 1,
        .platform = .windows,
        .system_libraries = &.{ "bcrypt", "secur32", "kernel32" },
        .zpm_dependencies = &.{ "win32", "packet", "crypto", "tls13" },
        .description = "TLS 1.3 integration and packet protection (RFC 9001)",
        .source = "src/transport/crypto.sig",
    },
    .{
        .scope = "zpm",
        .name = "recovery",
        .version = "0.1.0",
        .layer = 1,
        .platform = .any,
        .system_libraries = &.{},
        .zpm_dependencies = &.{"packet"},
        .description = "Loss detection and congestion control (RFC 9002, NewReno)",
        .source = "src/transport/recovery.sig",
    },
    .{
        .scope = "zpm",
        .name = "streams",
        .version = "0.1.0",
        .layer = 1,
        .platform = .any,
        .system_libraries = &.{},
        .zpm_dependencies = &.{"packet"},
        .description = "Stream management with flow control (RFC 9000)",
        .source = "src/transport/streams.sig",
    },
    .{
        .scope = "zpm",
        .name = "datagram",
        .version = "0.1.0",
        .layer = 1,
        .platform = .any,
        .system_libraries = &.{},
        .zpm_dependencies = &.{"packet"},
        .description = "DATAGRAM frame handling (RFC 9221)",
        .source = "src/transport/datagram.sig",
    },
    .{
        .scope = "zpm",
        .name = "telemetry",
        .version = "0.1.0",
        .layer = 1,
        .platform = .any,
        .system_libraries = &.{},
        .zpm_dependencies = &.{},
        .description = "Per-connection counters and diagnostics",
        .source = "src/transport/telemetry.sig",
    },
    .{
        .scope = "zpm",
        .name = "scheduler",
        .version = "0.1.0",
        .layer = 1,
        .platform = .windows,
        .system_libraries = &.{ "kernel32", "ws2_32", "bcrypt", "secur32" },
        .zpm_dependencies = &.{ "win32", "packet", "streams", "datagram", "recovery", "transport-crypto", "udp", "telemetry" },
        .description = "Packet assembly and pacing",
        .source = "src/transport/scheduler.sig",
    },
    .{
        .scope = "zpm",
        .name = "conn",
        .version = "0.1.0",
        .layer = 1,
        .platform = .windows,
        .system_libraries = &.{ "ws2_32", "bcrypt", "secur32", "kernel32" },
        .zpm_dependencies = &.{ "win32", "packet", "transport-crypto", "recovery", "streams", "datagram", "telemetry", "udp", "crypto-stream" },
        .description = "QUIC connection state machine (RFC 9000)",
        .source = "src/transport/conn.sig",
    },
    .{
        .scope = "zpm",
        .name = "appmap",
        .version = "0.1.0",
        .layer = 1,
        .platform = .any,
        .system_libraries = &.{},
        .zpm_dependencies = &.{ "streams", "datagram", "packet" },
        .description = "Application protocol mapping (registry ops to QUIC lanes)",
        .source = "src/transport/appmap.sig",
    },
    .{
        .scope = "zpm",
        .name = "transport",
        .version = "0.1.0",
        .layer = 1,
        .platform = .windows,
        .system_libraries = &.{ "ws2_32", "bcrypt", "secur32", "kernel32" },
        .zpm_dependencies = &.{ "udp", "packet", "transport-crypto", "recovery", "streams", "datagram", "scheduler", "conn", "telemetry", "appmap" },
        .description = "Coarse-grained re-export of all transport sub-modules",
        .source = "src/transport/root.sig",
    },
    // ── Layer 2: Render ──
    .{
        .scope = "zpm",
        .name = "color",
        .version = "0.1.0",
        .layer = 2,
        .platform = .any,
        .system_libraries = &.{},
        .zpm_dependencies = &.{},
        .description = "Color types and constants",
        .source = "src/render/color.sig",
    },
    .{
        .scope = "zpm",
        .name = "primitives",
        .version = "0.1.0",
        .layer = 2,
        .platform = .windows,
        .system_libraries = &.{},
        .zpm_dependencies = &.{ "gl", "color" },
        .description = "GL immediate-mode drawing: rect, line, candle, glow",
        .source = "src/render/primitives.sig",
    },
    .{
        .scope = "zpm",
        .name = "text",
        .version = "0.1.0",
        .layer = 2,
        .platform = .windows,
        .system_libraries = &.{},
        .zpm_dependencies = &.{ "gl", "win32", "color" },
        .description = "Bitmap font rasterization (Win32 GDI to GL texture atlas)",
        .source = "src/render/text.sig",
    },
    .{
        .scope = "zpm",
        .name = "icon",
        .version = "0.1.0",
        .layer = 2,
        .platform = .windows,
        .system_libraries = &.{},
        .zpm_dependencies = &.{ "gl", "win32" },
        .description = "ICO file loading to GL texture",
        .source = "src/render/icon.sig",
    },
    .{
        .scope = "zpm",
        .name = "render",
        .version = "0.1.0",
        .layer = 2,
        .platform = .windows,
        .system_libraries = &.{ "opengl32", "gdi32", "user32" },
        .zpm_dependencies = &.{ "color", "primitives", "text", "icon" },
        .description = "Coarse-grained re-export of all render subsystems",
        .source = "src/render/root.sig",
    },
};

/// Total number of official packages.
pub const package_count = packages.len;

/// Look up an official package by name.
pub fn findByName(name: []const u8) ?*const OfficialPackage {
    for (&packages) |*pkg| {
        if (eql(pkg.name, name)) return pkg;
    }
    return null;
}

/// Count of packages per layer (comptime constants).
pub const layer_0_count: usize = blk: {
    var c: usize = 0;
    for (packages) |pkg| {
        if (pkg.layer == 0) c += 1;
    }
    break :blk c;
};
pub const layer_1_count: usize = blk: {
    var c: usize = 0;
    for (packages) |pkg| {
        if (pkg.layer == 1) c += 1;
    }
    break :blk c;
};
pub const layer_2_count: usize = blk: {
    var c: usize = 0;
    for (packages) |pkg| {
        if (pkg.layer == 2) c += 1;
    }
    break :blk c;
};

fn eql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (ca != cb) return false;
    }
    return true;
}

// ── Tests ──

const testing = @import("std").testing;

test "official_packages: expected package count" {
    try testing.expectEqual(@as(usize, 57), package_count);
}

test "official_packages: layer 0 packages have no platform dependencies" {
    for (packages) |pkg| {
        if (pkg.layer == 0) {
            try testing.expectEqual(@as(usize, 0), pkg.system_libraries.len);
            try testing.expectEqual(Platform.any, pkg.platform);
        }
    }
}

test "official_packages: layer 0 includes portable AI foundations" {
    try testing.expectEqual(@as(usize, 13), layer_0_count);
    try testing.expect(findByName("ai-core") != null);
}

test "official_packages: findByName returns correct package" {
    const core = findByName("core").?;
    try testing.expectEqualStrings("zpm", core.scope);
    try testing.expectEqualStrings("core", core.name);
    try testing.expectEqual(@as(u2, 0), core.layer);
}

test "official_packages: findByName returns null for unknown" {
    try testing.expect(findByName("nonexistent") == null);
}

test "official_packages: all dependencies reference valid packages" {
    for (packages) |pkg| {
        for (pkg.zpm_dependencies) |dep_name| {
            const found = findByName(dep_name);
            if (found == null) {
                // Fail with a message about which dep is missing
                try testing.expect(false);
            }
        }
    }
}

test "official_packages: layer ordering — no package depends on a higher layer" {
    for (packages) |pkg| {
        for (pkg.zpm_dependencies) |dep_name| {
            if (findByName(dep_name)) |dep| {
                // dep.layer must be <= pkg.layer
                try testing.expect(dep.layer <= pkg.layer);
            }
        }
    }
}

test "official_packages: all scopes are 'zpm'" {
    for (packages) |pkg| {
        try testing.expectEqualStrings("zpm", pkg.scope);
    }
}

test "official_packages: all versions are '0.1.0'" {
    for (packages) |pkg| {
        try testing.expectEqualStrings("0.1.0", pkg.version);
    }
}
