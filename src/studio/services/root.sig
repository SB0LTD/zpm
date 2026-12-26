//! Network and storage services for a native studio: one build module, no
//! heap, Windows. See each file for its own rules.
pub const sys = @import("sys.sig");
pub const text = @import("text.sig");
pub const hashing = @import("hashing.sig");
pub const net_socket = @import("net_socket.sig");
pub const gguf_name = @import("gguf_name.sig");
pub const http_stream = @import("http_stream.sig");
pub const hub = @import("hub.sig");
pub const record_log = @import("record_log.sig");
pub const store = @import("store.sig");
pub const secrets = @import("secrets.sig");
pub const xet = @import("xet.sig");
pub const downloads = @import("downloads.sig");
pub const gguf_header = @import("gguf_header.sig");
pub const inventory = @import("inventory.sig");
pub const api_keys = @import("api_keys.sig");
pub const http_server = @import("http_server.sig");

test {
    _ = xet;
    _ = sys;
    _ = text;
    _ = hashing;
    _ = net_socket;
    _ = gguf_name;
    _ = http_stream;
    _ = hub;
    _ = @import("http_stream_test.sig");
    _ = @import("hub_test.sig");
    _ = record_log;
    _ = store;
    _ = @import("store_test.sig");
    _ = secrets;
    _ = downloads;
    _ = inventory;
    _ = @import("inventory_test.sig");
    _ = @import("downloads_test.sig");
    _ = api_keys;
    _ = http_server;
    _ = @import("http_server_test.sig");
}
