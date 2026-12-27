const std = @import("std");
const testing = std.testing;
const http = @import("http_stream.sig");
const hub = @import("hub.sig");
const text = @import("text.sig");
const support = @import("test_support.sig");

var ex: http.Exchange = .{};
var server: support.Server = .{};
var buffer: [256 * 1024]u8 = undefined;
var store: [64 * 1024]u8 = undefined;
var last_target: [2048]u8 = undefined;
var last_len: usize = 0;

const page1 =
    \\[{"_id":"1","id":"unsloth/Qwen3-8B-GGUF","likes":12,"private":false,"gated":false,"downloads":3400,"tags":["gguf","license:apache-2.0","base_model:Qwen/Qwen3-8B","base_model:quantized:Qwen/Qwen3-8B"],"pipeline_tag":"text-generation","createdAt":"2025-04-28T10:00:00.000Z","gguf":{"total":8190735360,"architecture":"qwen3","context_length":40960,"chat_template":"{% if x %}\n\"[]{}\""},"sha":"0123456789abcdef0123456789abcdef01234567"},
    \\ {"id":"meta-llama/Llama-3-8B","gated":"manual","private":true,"tags":["safetensors"],"unknown":{"a":[1,{"b":null}]}}]
;
const tree =
    \\[{"type":"directory","oid":"aa","size":0,"path":"UD-Q2_K_XL"},
    \\{"type":"file","oid":"00112233445566778899aabbccddeeff00112233","size":50,"lfs":{"oid":"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad","size":1000,"pointerSize":135},"path":"M-Q4_K_M.gguf"},
    \\{"type":"file","oid":"00112233445566778899aabbccddeeff00112233","size":77,"path":"README.md"},
    \\{"type":"file","oid":"00","size":10,"lfs":{"oid":"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad","size":10},"path":"UD-Q2_K_XL/M-UD-Q2_K_XL-00001-of-00003.gguf"},
    \\{"type":"file","oid":"00","size":20,"path":"UD-Q2_K_XL/M-UD-Q2_K_XL-00003-of-00003.gguf"},
    \\{"type":"file","oid":"00","size":5,"path":"mmproj-F16.gguf"}]
;

fn handler(_: *support.Server, c: *support.Conn) void {
    const t = c.target();
    last_len = @min(t.len, last_target.len);
    @memcpy(last_target[0..last_len], t[0..last_len]);
    const auth = c.header("authorization");
    if (std.mem.find(u8, t, "cursor=evil") != null) return c.ok("[]");
    if (std.mem.find(u8, t, "cursor=two") != null) return c.ok("[{\"id\":\"a/b\"}]");
    if (c.is("GET /api/models?")) {
        const evil = std.mem.find(u8, t, "search=evil") != null;
        c.print("HTTP/1.1 200 OK\r\nLink: <http://127.0.0.1:{d}/api/models?cursor=two>; rel=\"next\"\r\nContent-Length: {d}\r\n\r\n", .{ if (evil) 1 else server.listener.port, page1.len });
        return c.send(page1);
    }
    if (c.is("GET /api/datasets/o/d/tree/main?")) return c.ok(tree);
    if (c.is("GET /api/models/o/anon")) return fail(c, 401, "GatedRepo", "Access to model o/anon is restricted.");
    if (c.is("GET /api/models/o/ask")) return fail(c, 403, "GatedRepo", "Access to model o/ask is restricted and you are not in the authorized list. Visit https://huggingface.co/o/ask to ask for access.");
    if (c.is("GET /api/models/o/wait")) return fail(c, 403, "GatedRepo", "Your request to access model o/wait is awaiting a review from the repo authors.");
    if (c.is("GET /api/models/o/no")) return fail(c, 403, "GatedRepo", "Your request to access model o/no has been rejected by the repo's authors.");
    if (c.is("GET /api/models/o/gone")) return fail(c, 401, "RepoNotFound", "Repository not found");
    if (c.is("GET /api/models/o/echo")) return fail(c, 401, "X", "bad token hf_secret");
    if (c.is("GET /api/models/o/busy")) return c.send("HTTP/1.1 429 Too Many Requests\r\nRetry-After: 17\r\nContent-Length: 21\r\n\r\n{\"error\":\"slow down\"}");
    if (c.is("GET /api/models/o/down")) return fail(c, 503, "", "");
    if (c.is("GET /api/models/o/junk")) return c.ok("<html>");
    if (c.is("GET /api/models/o/half")) return c.ok("{\"id\":\"o/half\",\"tags\":[\"a\"");
    if (c.is("GET /o/r/raw/main/README.md")) return c.ok("# Card \xD7\xA9\xD7\xA9");
    if (c.is("GET /o/none/raw/main/README.md")) return fail(c, 404, "EntryNotFound", "Entry not found");
    if (c.is("GET /api/whoami-v2")) {
        if (auth != null and std.mem.eql(u8, auth.?, "Bearer good")) return c.ok("{\"type\":\"user\",\"name\":\"someone\"}");
        return fail(c, 401, "", "Invalid username or password.");
    }
    fail(c, 404, "RepoNotFound", "");
}

fn fail(c: *support.Conn, status: u16, code: []const u8, message: []const u8) void {
    c.print("HTTP/1.1 {d} X\r\nX-Error-Code: {s}\r\nX-Error-Message: {s}\r\nContent-Length: 0\r\n\r\n", .{ status, code, message });
}

test "hub: search, paging, files, card, errors" {
    try server.start(handler, null);
    defer server.finish();
    var base_buf: [64]u8 = undefined;
    var client: hub.Client = .{ .exchange = &ex, .buffer = &buffer, .base = server.url(&base_buf, "") };
    var arena: text.Arena = .{ .buf = &store };
    var rows: [8]hub.Repo = undefined;
    var page: hub.Page = .{};

    const got = try client.search(.model, .{ .search = "a&b c", .filters = &.{"license:mit"}, .sort = .downloads, .limit = 2 }, &rows, &arena, &page);
    try testing.expect(std.mem.startsWith(u8, last_target[0..last_len], "/api/models?limit=2&sort=downloads&direction=-1&search=a%26b%20c&filter=license%3Amit&expand%5B%5D=downloads"));
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqualStrings("unsloth/Qwen3-8B-GGUF", got[0].id);
    try testing.expectEqualStrings("apache-2.0", got[0].license);
    try testing.expectEqualStrings("Qwen/Qwen3-8B", got[0].base_model);
    try testing.expectEqual(@as(?u64, 8190735360), got[0].parameters);
    try testing.expectEqual(@as(?u64, 40960), got[0].context_length);
    try testing.expectEqualStrings("qwen3", got[0].architecture);
    try testing.expect(got[0].gguf and !got[0].safetensors and got[0].hasTag("GGUF"));
    try testing.expectEqual(hub.Gate.manual, got[1].gate);
    try testing.expect(got[1].private and got[1].safetensors);
    try testing.expect(page.more());
    const second = try client.searchNext(rows[2..], &arena, &page);
    try testing.expectEqualStrings("a/b", second[0].id);
    try testing.expect(!page.more());
    // A next link that points at another server is not followed.
    _ = try client.search(.model, .{ .search = "evil" }, &rows, &arena, &page);
    try testing.expect(!page.more());
    try testing.expectError(error.RowsFull, client.search(.model, .{}, rows[0..1], &arena, &page));
    var no_text: text.Arena = .{ .buf = store[0..10] };
    try testing.expectError(error.TextFull, client.search(.model, .{}, &rows, &no_text, &page));

    var files: [8]hub.File = undefined;
    const list = try client.files(.dataset, "o/d", "main", &files, &arena);
    try testing.expectEqual(@as(usize, 5), list.len);
    try testing.expectEqual(@as(u64, 1000), list[0].size);
    try testing.expect(list[0].digest == .sha256 and list[1].digest == .git_sha1);
    var quants: [4]hub.Quant = undefined;
    var group: [8]u16 = undefined;
    const q = try hub.groupQuants(list, &quants, &group);
    try testing.expectEqual(@as(usize, 3), q.len);
    try testing.expect(q[0].complete() and !q[1].complete());
    try testing.expectEqualStrings("UD-Q2_K_XL", q[1].label);
    try testing.expectEqual(@as(u64, 30), q[1].size);
    try testing.expectEqual(.projector, q[2].role);
    try testing.expectEqual(hub.no_group, group[1]);
    const twice = [_]hub.File{ .{ .path = "a-00001-of-00002.gguf", .size = 1 }, .{ .path = "a-00001-of-00002.gguf", .size = 1 } };
    try testing.expect(!(try hub.groupQuants(&twice, &quants, &group))[0].complete());

    var card: [64]u8 = undefined;
    var shown = try client.card(.model, "o/r", "main", &card);
    try testing.expectEqualStrings("# Card \xD7\xA9\xD7\xA9", shown.text);
    try testing.expect(!shown.truncated);
    shown = try client.card(.model, "o/r", "main", card[0..10]);
    try testing.expect(shown.truncated and std.unicode.utf8ValidateSlice(shown.text));
    try testing.expectError(error.NotFound, client.card(.model, "o/none", "main", &card));

    try testing.expectError(error.TokenRequired, client.repo(.model, "o/anon", &arena));
    try testing.expectError(error.TokenRequired, client.whoami(&arena));
    client.token = "hf_secret";
    try testing.expectError(error.GatedNotRequested, client.repo(.model, "o/ask", &arena));
    try testing.expectError(error.GatedPending, client.repo(.model, "o/wait", &arena));
    try testing.expectError(error.GatedDenied, client.repo(.model, "o/no", &arena));
    try testing.expectError(error.NotFoundOrPrivate, client.repo(.model, "o/gone", &arena));
    try testing.expectError(error.TokenRejected, client.repo(.model, "o/echo", &arena));
    try testing.expectEqualStrings("", client.detail.message());
    try testing.expectError(error.TokenRejected, client.whoami(&arena));
    client.token = "good";
    try testing.expectEqualStrings("someone", (try client.whoami(&arena)).name);
    try testing.expectError(error.RateLimited, client.repo(.model, "o/busy", &arena));
    try testing.expectEqual(@as(u32, 17), client.detail.retry_after_s);
    try testing.expectEqualStrings("slow down", client.detail.message());
    try testing.expectError(error.ServerError, client.repo(.model, "o/down", &arena));
    try testing.expectError(error.BadAnswer, client.repo(.model, "o/junk", &arena));
    try testing.expectError(error.BadAnswer, client.repo(.model, "o/half", &arena));
    try testing.expectError(error.InvalidRepoId, client.repo(.model, "../../x", &arena));
    client.buffer = buffer[0..100];
    try testing.expectError(error.AnswerTooLarge, client.search(.model, .{}, &rows, &arena, &page));
}

test "hub: pasted references" {
    const r = hub.parseRepoRef(" https://huggingface.co/datasets/o/d-1/tree/main?x=1 ").?;
    try testing.expectEqual(hub.Kind.dataset, r.kind);
    try testing.expectEqualStrings("o/d-1", r.id);
    try testing.expectEqualStrings("gpt2", hub.parseRepoRef("gpt2").?.id);
    for ([_][]const u8{ "", "..", "a/../b", "a//b", "a b/c", ".x/y", "o/n.", "a..b/c" }) |bad| try testing.expect(hub.parseRepoRef(bad) == null);
}
