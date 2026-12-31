//! Tests of the services that also work on Linux, for a build without the
//! others: they need libc and the modules root.sig needs.
test {
    _ = @import("sys.sig");
    _ = @import("big.sig");
    _ = @import("text.sig");
    _ = @import("hashing.sig");
    _ = @import("net_socket.sig");
    _ = @import("http_stream.sig");
    _ = @import("http_stream_test.sig");
    _ = @import("api_keys.sig");
    _ = @import("tls_serve.sig");
    _ = @import("http_server.sig");
    _ = @import("http_server_test.sig");
}
