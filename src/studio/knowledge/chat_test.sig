const std = @import("std");
const testing = std.testing;
const services = @import("studio_services");
const values = @import("json_value.sig");
const parts = @import("chat_parts.sig");
const out = @import("chat_export.sig");
const in = @import("chat_import.sig");
const zip = @import("zip.sig");
const Chat = services.store.Chat;
const Message = services.store.Message;

const S = struct {
    var mem: in.Storage(64 * 1024, 256, 64 * 1024) = undefined;
    var buf: [256 * 1024]u8 = undefined;
    var buf2: [256 * 1024]u8 = undefined;
};

/// Keeps what it is given.
const Keep = struct {
    arena: [64 * 1024]u8 = undefined,
    used: usize = 0,
    chats: [16]in.Chat = undefined,
    starts: [17]usize = undefined,
    leaves: [16]u64 = undefined,
    n: usize = 0,
    rows: [128]Message = undefined,
    rows_n: usize = 0,

    fn sink(k: *Keep) in.Sink {
        return .{ .ctx = k, .begin = begin, .message = message, .end = end };
    }
    fn dup(k: *Keep, s: []const u8) []const u8 {
        const o = k.arena[k.used..][0..s.len];
        @memcpy(o, s);
        k.used += s.len;
        return o;
    }
    fn begin(ctx: *anyopaque, c: *const in.Chat) in.SinkError!bool {
        const k: *Keep = @ptrCast(@alignCast(ctx));
        for (k.chats[0..k.n]) |x| if (x.fingerprint == c.fingerprint) return false;
        k.chats[k.n] = c.*;
        inline for (.{ "title", "model", "project", "section", "extra" }) |f| @field(k.chats[k.n].info, f) = k.dup(@field(c.info, f));
        k.starts[k.n] = k.rows_n;
        return true;
    }
    fn message(ctx: *anyopaque, m: *const Message) in.SinkError!void {
        const k: *Keep = @ptrCast(@alignCast(ctx));
        if (m.id != k.rows_n - k.starts[k.n] + 1 or m.parent >= m.id) return error.StoreFailed;
        k.rows[k.rows_n] = m.*;
        inline for (.{ "model", "meta", "content" }) |f| @field(k.rows[k.rows_n], f) = k.dup(@field(m, f));
        k.rows_n += 1;
    }
    fn end(ctx: *anyopaque, leaf: u64, _: u32) in.SinkError!void {
        const k: *Keep = @ptrCast(@alignCast(ctx));
        k.leaves[k.n] = leaf;
        k.n += 1;
        k.starts[k.n] = k.rows_n;
    }
    fn messages(k: *const Keep, i: usize) []const Message {
        return k.rows[k.starts[i]..k.starts[i + 1]];
    }
};
var keep: Keep = .{};
var report: in.Report = .{};

fn take(file: []const u8) !void {
    keep = .{};
    report = .{};
    try in.read(file, S.mem.memory(), keep.sink(), &report);
}

fn write(format: out.Format, options: out.Options, c: *const Chat, messages: []const Message, leaf: u64) ![]const u8 {
    var w: std.Io.Writer = .fixed(&S.buf);
    var e: out.Exporter = .{ .w = &w, .format = format, .options = options };
    var line: [64]u32 = undefined;
    try e.begin();
    _ = try e.chat(c, messages, try out.branch(messages, leaf, &line));
    try e.end();
    return w.buffered();
}

const call_meta = "{\"parts\":[[\"reasoning\",0,3],[\"text\",0,3],[\"tool_call\",22,7]]}";
const sample = [_]Message{
    .{ .id = 1, .role = .system, .content = "Be \"kind\"." },
    .{ .id = 2, .parent = 1, .role = .user, .created_ms = 5, .content = "<b>\u{5e9}\u{5dc}\u{5d5}\u{5dd}</b>\n```\ncode & \"q\"\n```" },
    .{ .id = 4, .parent = 2, .role = .assistant, .model = "m", .content = "other", .meta = "not json" },
    .{ .id = 5, .parent = 2, .role = .assistant, .model = "m", .content = "hmmSee{\"id\":\"c1\",\"name\":\"f\"}{\"q\":1}", .meta = call_meta },
    .{ .id = 6, .parent = 5, .role = .tool, .content = "{\"id\":\"c1\"}42", .meta = "{\"parts\":[[\"tool_result\",11,2]]}" },
    .{ .id = 9, .parent = 6, .role = .assistant, .content = "It is 42.\x01\xff" },
};
const chat: Chat = .{ .id = 0xABCDEF0123456789, .title = "A, \"b\"\n</title>", .model = "m", .project = "p", .extra = "{\"x\":1}", .created_ms = 1000, .updated_ms = 2000, .pinned = true };

test "chats: the backup brings everything back" {
    const file = try write(.backup, .{}, &chat, &sample, 0);
    try testing.expect(values.valid(file));
    try take(file);
    try testing.expectEqual(@as(u32, 1), report.chats);
    const c = keep.chats[0].info;
    inline for (.{ "title", "model", "project", "section", "extra" }) |f| try testing.expectEqualStrings(@field(chat, f), @field(c, f));
    try testing.expect(c.id == chat.id and c.pinned and !c.archived and c.created_ms == 1000 and c.updated_ms == 2000);
    const got = keep.messages(0);
    try testing.expectEqual(sample.len, got.len);
    // Ids without gaps, the same tree.
    const parents = [_]u64{ 0, 1, 2, 2, 4, 5 };
    for (sample, got, parents) |a, b, p| {
        try testing.expectEqualStrings(a.content, b.content);
        try testing.expectEqualStrings(a.meta, b.meta);
        try testing.expectEqualStrings(a.model, b.model);
        try testing.expect(a.role == b.role and a.created_ms == b.created_ms and b.parent == p);
    }
    try testing.expectEqual(@as(u64, 6), keep.leaves[0]);
    // The same file again: nothing new.
    try in.read(file, S.mem.memory(), keep.sink(), &report);
    try testing.expectEqual(@as(u32, 1), report.already_present);
}

test "chats: forms for reading and training" {
    try testing.expectEqualStrings(
        "# A, \"b\" </title>\n\n## System\n\nBe \"kind\".\n\n## User\n\n<b>\u{5e9}\u{5dc}\u{5d5}\u{5dd}</b>\n```\ncode & \"q\"\n```\n" ++
            "\n## Assistant\n\nSee\n\n**Tool: f**\n\n```json\n{\"q\":1}\n```\n\n## Tool\n\n**Result**\n\n```\n42\n```\n\n## Assistant\n\nIt is 42.\x01\xff\n",
        try write(.markdown, .{}, &chat, &sample, 9),
    );
    const page = try write(.html, .{ .reasoning = true }, &chat, &sample, 0);
    try testing.expect(std.mem.find(u8, page, "&lt;b&gt;\u{5e9}") != null);
    try testing.expect(std.mem.find(u8, page, "<pre><code>code &amp; &quot;q&quot;\n</code></pre>") != null);
    try testing.expect(std.mem.find(u8, page, "<summary>Thinking</summary>") != null);
    try testing.expect(std.mem.find(u8, page, "<script") == null and std.mem.find(u8, page, "http://") == null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, page, "</title>"));

    const line = try write(.chat_jsonl, .{ .reasoning = true }, &chat, &sample, 0);
    try testing.expect(values.valid(line));
    @memcpy(S.buf2[0..line.len], line);
    try testing.expectEqualStrings(
        \\{"messages":[{"role":"system","content":"Be \"kind\"."},{"role":"user","content":"<b>שלום</b>\n```\ncode & \"q\"\n```"},{"role":"assistant","reasoning_content":"hmm","content":"See","tool_calls":[{"id":"c1","type":"function","function":{"name":"f","arguments":"{\"q\":1}"}}]},{"role":"tool","tool_call_id":"c1","content":"42"},{"role":"assistant","content":"It is 42.\u0001�"}]}
        \\
    , line);
    try testing.expectEqualStrings(
        \\{"conversations":[{"from":"system","value":"Be \"kind\"."},{"from":"human","value":"<b>שלום</b>\n```\ncode & \"q\"\n```"},{"from":"gpt","value":"See"},{"from":"function_call","value":"{\"name\":\"f\",\"arguments\":{\"q\":1}}"},{"from":"observation","value":"42"},{"from":"gpt","value":"It is 42.\u0001�"}]}
        \\
    , try write(.sharegpt_jsonl, .{}, &chat, &sample, 0));
    try testing.expectEqualStrings(
        \\{"instruction":"<b>שלום</b>\n```\ncode & \"q\"\n```","input":"","output":"other","system":"Be \"kind\".","history":[]}
        \\
    , try write(.alpaca_jsonl, .{}, &chat, &sample, 4));
    const csv = try write(.csv, .{ .combined = true }, &chat, &sample, 4);
    try testing.expectStringStartsWith(csv, "chat,title,role,content\r\n1,\"A, \"\"b\"\"\n</title>\",system,\"Be \"\"kind\"\".\"\r\n");

    // Our own lines come back as the same chat.
    try take(S.buf2[0..line.len]);
    try testing.expectEqual(@as(usize, 5), keep.messages(0).len);
    try testing.expectEqualStrings("hmmSee{\"id\":\"c1\",\"name\":\"f\"}{\"q\":1}", keep.messages(0)[2].content);
    var p = parts.Parts.init(keep.messages(0)[3].meta, keep.messages(0)[3].content);
    try testing.expectEqualStrings("c1", p.next().?.attrs.get("id").escaped().?);
    const rows = try write(.messages_jsonl, .{}, &chat, &sample, 0);
    try testing.expectEqual(@as(usize, 5), std.mem.countScalar(u8, rows, '\n'));
    @memcpy(S.buf2[0..rows.len], rows);
    try take(S.buf2[0..rows.len]);
    try testing.expectEqual(@as(usize, 5), keep.messages(0).len);

    // Nothing to train on; a broken chain.
    var w: std.Io.Writer = .fixed(&S.buf);
    var e: out.Exporter = .{ .w = &w, .format = .chat_jsonl };
    try testing.expect(!try e.chat(&chat, sample[0..2], &.{ 0, 1 }));
    try testing.expectEqual(@as(u32, 1), e.skipped);
    var ids: [8]u32 = undefined;
    const loop = [_]Message{ .{ .id = 1, .parent = 2, .role = .user }, .{ .id = 2, .parent = 1, .role = .user } };
    try testing.expectError(error.BrokenBranch, out.branch(&loop, 0, &ids));
}

const chatgpt =
    \\[{"title":"T\u00e9st","create_time":1700000000.5,"update_time":1700000100,"current_node":"n5","conversation_id":"conv-1","is_archived":true,"default_model_slug":"gpt-x",
    \\"mapping":{
    \\"n3":{"id":"n3","message":{"author":{"role":"user"},"content":{"content_type":"multimodal_text","parts":[{"content_type":"image_asset_pointer"},"What?"]},"create_time":1700000001,"metadata":{"attachments":[{"name":"a.png","mime_type":"image/png"}]},"recipient":"all"},"parent":"hidden","children":["n4","n5"]},
    \\"root":{"id":"root","message":null,"parent":null,"children":["hidden"]},
    \\"hidden":{"id":"hidden","message":{"author":{"role":"system"},"content":{"content_type":"text","parts":[""]},"metadata":{"is_visually_hidden_from_conversation":true}},"parent":"root","children":["n3"]},
    \\"n4":{"id":"n4","message":{"author":{"role":"assistant"},"content":{"content_type":"text","parts":["First try"]},"recipient":"all","metadata":{"model_slug":"gpt-y"}},"parent":"n3","children":[]},
    \\"n5a":{"id":"n5a","message":{"author":{"role":"assistant"},"content":{"content_type":"code","language":"python","text":"1+1"},"recipient":"python"},"parent":"n3","children":["n5b"]},
    \\"n5b":{"id":"n5b","message":{"author":{"role":"tool","name":"python"},"content":{"content_type":"execution_output","text":"2"}},"parent":"n5a","children":["n5"]},
    \\"n5":{"id":"n5","message":{"author":{"role":"assistant"},"content":{"content_type":"text","parts":["Two\ue200cite\ue202turn0search0\ue201."]},"recipient":"all"},"parent":"n5b","children":[]},
    \\"x1":{"id":"x1","message":null,"parent":"x2","children":["x2"]},"x2":{"id":"x2","message":null,"parent":"x1","children":["x1"]}
    \\}},{"title":"Empty","mapping":{},"conversation_id":"conv-2"}]
;

test "chats: ChatGPT, also in its ZIP" {
    var w: zip.Writer = .{ .buf = &S.buf };
    try w.add("user.json", "{\"id\":\"u\"}");
    try w.add("chat.html", "<html>");
    try w.add("conversations.json", chatgpt);
    const packed_ = try w.finish();
    for ([_][]const u8{ chatgpt, packed_ }) |file| {
        try take(file);
        try testing.expectEqual(@as(u32, 1), report.chats);
        try testing.expectEqual(@as(u32, 1), report.empty);
        try testing.expectEqual(@as(u32, 2), report.dropped);
        const c = keep.chats[0].info;
        try testing.expectEqualStrings("T\u{e9}st", c.title);
        try testing.expect(c.archived and c.created_ms == 1700000000500);
        const m = keep.messages(0);
        try testing.expectEqual(@as(usize, 5), m.len);
        try testing.expectEqualStrings("What?{\"name\":\"a.png\",\"type\":\"image/png\"}", m[0].content);
        try testing.expectEqualStrings("First try", m[1].content);
        try testing.expectEqualStrings("gpt-y", m[1].model);
        try testing.expectEqualStrings("{\"name\":\"python\"}1+1", m[2].content);
        try testing.expect(m[2].parent == 1 and m[3].role == .tool and m[3].parent == 3);
        try testing.expectEqualStrings("Two.", m[4].content);
        try testing.expectEqual(@as(u64, 5), keep.leaves[0]);
    }
    try testing.expectEqual(@as(u32, 2), report.other_files);
}

test "chats: Claude" {
    try take(
        \\[{"uuid":"u1","name":"Hi","created_at":"2024-05-01T10:00:00.123456Z","updated_at":"2024-05-01T10:00:10Z","chat_messages":[
        \\{"uuid":"a","parent_message_uuid":"00000000-0000-4000-8000-000000000000","sender":"human","text":"Q","content":[{"type":"text","text":"Q"}],"created_at":"2024-05-01T10:00:00Z","attachments":[{"file_name":"n.txt","file_type":"text/plain","extracted_content":"body"}],"files":[{"file_name":"p.png"}]},
        \\{"uuid":"b","parent_message_uuid":"a","sender":"assistant","text":"","content":[{"type":"thinking","thinking":"hm"},{"type":"text","text":"Let me look."},{"type":"tool_use","id":"t1","name":"search","input":{"q":1}},{"type":"tool_result","tool_use_id":"t1","name":"search","content":[{"type":"text","text":"found"}]},{"type":"text","text":"Done."}]},
        \\{"uuid":"c","parent_message_uuid":"a","sender":"assistant","text":"Again","content":[]}
        \\]}]
    );
    const m = keep.messages(0);
    try testing.expectEqual(@as(usize, 5), m.len);
    try testing.expectEqualStrings("Q{\"name\":\"n.txt\",\"type\":\"text/plain\"}body{\"name\":\"p.png\"}", m[0].content);
    try testing.expectEqualStrings("hmLet me look.{\"id\":\"t1\",\"name\":\"search\"}{\"q\":1}", m[1].content);
    try testing.expect(m[2].role == .tool and m[3].role == .assistant and m[3].parent == 3);
    try testing.expectEqualStrings("Done.", m[3].content);
    try testing.expectEqual(@as(u64, 1), m[4].parent);
    try testing.expectEqual(@as(i64, 1714557600000), keep.chats[0].info.created_ms);
    try testing.expectEqual(@as(u32, 1), report.missing_attachments);
}

test "chats: lists of messages" {
    try take("[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"a\"},{\"type\":\"image_url\",\"image_url\":{\"url\":\"http://x\"}}]},{\"role\":\"assistant\",\"content\":null,\"tool_calls\":[{\"id\":\"1\",\"function\":{\"name\":\"f\",\"arguments\":\"{}\"}}]}]");
    try testing.expectEqual(@as(usize, 2), keep.messages(0).len);
    try take("{\"messages\":[{\"role\":\"user\",\"content\":\"a\"}]}\n{\"messages\":[{\"role\":\"user\",\"content\":\"b\"}]}\n{broken\n");
    try testing.expect(report.chats == 2 and report.failed == 1);
    try take("{\"conversations\":[{\"from\":\"human\",\"value\":\"a\"},{\"from\":\"gpt\",\"value\":\"b\"}]}");
    try testing.expectEqual(.assistant, keep.messages(0)[1].role);
    try take("[{\"instruction\":\"do\",\"input\":\"this\",\"output\":\"done\",\"history\":[[\"q\",\"a\"]]}]");
    try testing.expectEqualStrings("do\n\nthis", keep.messages(0)[2].content);
    try take("[{\"id\":\"1\",\"title\":\"W\",\"chat\":{\"history\":{\"currentId\":\"m2\",\"messages\":{\"m1\":{\"id\":\"m1\",\"parentId\":null,\"role\":\"user\",\"content\":\"q\",\"timestamp\":1700000000},\"m2\":{\"id\":\"m2\",\"parentId\":\"m1\",\"role\":\"assistant\",\"content\":\"a\",\"model\":\"z\"}}}}}]");
    try testing.expect(keep.leaves[0] == 2 and std.mem.eql(u8, keep.chats[0].info.title, "W"));
    try testing.expectError(error.UnknownFormat, take("{\"a\":1}"));
    try testing.expectError(error.NotJson, take("hello"));
    try testing.expectError(error.NotJson, take("  "));
}

test "chats: random damage" {
    var random = std.Random.DefaultPrng.init(3);
    const r = random.random();
    const backup = try write(.backup, .{}, &chat, &sample, 0);
    @memcpy(S.buf2[0..backup.len], backup);
    var b: [8192]u8 = undefined;
    for (0..20_000) |round| {
        const seed: []const u8 = if (round % 2 == 0) chatgpt else S.buf2[0..backup.len];
        @memcpy(b[0..seed.len], seed);
        // Whole words exchanged keep it JSON more often than single bytes.
        for (0..1 + round % 4) |_| {
            if (r.boolean()) {
                b[r.uintLessThan(usize, seed.len)] = "0123456789\"{}[],:nx"[r.uintLessThan(usize, 19)];
            } else {
                const n = 1 + r.uintLessThan(usize, 12);
                const from = r.uintLessThan(usize, seed.len - n);
                const to = r.uintLessThan(usize, seed.len - n);
                std.mem.copyForwards(u8, b[to..][0..n], seed[from..][0..n]);
            }
        }
        take(b[0..seed.len]) catch |err| if (err == error.StoreFailed) return err;
    }
}
