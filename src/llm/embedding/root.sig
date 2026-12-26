//! Texts to vectors for search by meaning: the model, the protocol of the
//! engine process around it (tools/embed_engine.sig) and the client that
//! gives knowledge bases their `search.Embedder`.
pub const e5 = @import("e5.sig");
pub const protocol = @import("protocol.sig");
pub const client = @import("client.sig");

test {
    _ = e5;
    _ = e5.unigram;
    _ = protocol;
    _ = client;
}
