//! Exports a model: safetensors or GGUF in, GGUF or safetensors out, with a
//! LoRA adapter merged in or turned into a GGUF of its own.
//!
//! Every output line is one JSON object:
//!   {"ev":"progress","phase":"exporting","stage":"blk.3.attn_q.weight","file":1,"files":2,"done":123,"total":456}
//!   {"ev":"note","text":"..."}
//!   {"ev":"file","path":"...","bytes":123,"planned":false}
//!   {"ev":"experts","all":32,"used":8}      the source is made of experts that can be left out
//!   {"ev":"done","ms":1234}
//!   {"ev":"error","code":"NotEnoughSpace","message":"...","about":"..."}
//!   {"ev":"cancelled"}
//! The line {"op":"cancel"} on standard input stops the export. Exit code 0:
//! done, 1: failed, 2: cancelled, 3: wrong arguments.
const std = @import("std");
const process = @import("sig_process");
const pull = @import("json_pull");
const page_region = @import("page_region");
const stdio = @import("engine_stdio");
const model_export = @import("model_export");
const job = model_export.job;
const mix = model_export.mix;

const usage =
    \\export_model --source PATH --out FOLDER --name NAME [options]
    \\
    \\  --source PATH      folder with config.json and safetensors, or a .gguf file
    \\  --out FOLDER       where the files go
    \\  --name NAME        start of the file names
    \\  --method M         gguf (default), merged, adapter-gguf, adapter,
    \\                     npu (model.q4nx from a GGUF, for AMD's neural processor)
    \\  --type LIST        GGUF types, such as Q4_K_M,Q8_0 (adapter-gguf: Q8_0, F16, BF16, F32)
    \\  --weights T        merged: f16, bf16, f32, or keep (default); or 8 and 4
    \\                     bits as compressed-tensors: FP8, FP8-static, INT8,
    \\                     INT8-W8A16, INT4, NVFP4, NVFP4-W4A16, MXFP4, MXFP8
    \\                     (NVFP4 and FP8-static need an --imatrix that
    \\                     expert_check --matrix wrote)
    \\  --adapter FOLDER   LoRA adapter (PEFT) to merge or convert
    \\  --imatrix FILE     importance matrix (.gguf or .dat)
    \\  --split-mb N       largest size of one file
    \\  --threads N        1 to 8 (default 8)
    \\  --memory-mb N      working memory (default 1024)
    \\  --no-mtp           leave out the extra prediction layers
    \\  --requantize       allow new types from already quantized weights
    \\  --leave-out N      of a model made of experts: N of 100 experts of each layer
    \\                     go; GGUF: the file is NAME.gguf and keeps its types. With
    \\                     --imatrix that matrix is cut too: NAME.imatrix.gguf
    \\  --experts FILE     which ones: what expert_check wrote (not for --plan)
    \\  --replace          overwrite existing outputs
    \\  --fresh            do not go on with a half-written file
    \\  --no-verify        skip reading the result back
    \\  --plan             only report files and exact sizes
    \\  --matrix-later     with --plan: the importance matrix is made first
    \\  --list-types       print the types and stop
    \\
;

const App = struct {
    host: stdio.Host,
    line: [32768]u8 = undefined,
    typed: [4096]u8 = undefined,
    typed_len: usize = 0,
    input_open: bool = true,
    cancelled: bool = false,
    last_look: u64 = 0,
    last_report: u64 = 0,
    last_phase: ?job.Phase = null,
    broken: bool = false,

    fn send(a: *App, w: *pull.Writer) void {
        w.endObject();
        if (w.overflow) return a.fail("LineTooLong", "A message was too long to print.", "");
        const n = w.bytes().len;
        a.line[n] = '\n';
        // Nobody listens any more: stop at the next chance.
        a.host.write(a.line[0 .. n + 1]) catch {
            a.broken = true;
        };
    }
    fn start(a: *App, kind: []const u8) pull.Writer {
        var w = pull.Writer.init(a.line[0 .. a.line.len - 1]);
        w.beginObject();
        w.field("ev", kind);
        return w;
    }
    fn fail(a: *App, code: []const u8, message: []const u8, about: []const u8) void {
        var w = a.start("error");
        w.field("code", code);
        w.field("message", message);
        w.field("about", about[0..@min(about.len, 4000)]);
        a.send(&w);
    }

    fn report(raw: *anyopaque, e: *const job.Event) void {
        const a: *App = @ptrCast(@alignCast(raw));
        const now = a.host.nowNs();
        if (a.last_phase == e.phase and now -% a.last_report < 200 * std.time.ns_per_ms) return;
        a.last_report = now;
        a.last_phase = e.phase;
        var w = a.start("progress");
        w.field("phase", @tagName(e.phase));
        w.field("stage", e.stage);
        w.key("file");
        w.int(e.file);
        w.key("files");
        w.int(e.files);
        w.key("done");
        w.int(@intCast(e.done));
        w.key("total");
        w.int(@intCast(e.total));
        a.send(&w);
    }
    fn note(raw: *anyopaque, text: []const u8) void {
        const a: *App = @ptrCast(@alignCast(raw));
        var w = a.start("note");
        w.field("text", text);
        a.send(&w);
    }
    fn output(raw: *anyopaque, path: []const u8, bytes: u64, planned: bool) void {
        const a: *App = @ptrCast(@alignCast(raw));
        var w = a.start("file");
        w.field("path", path);
        w.key("bytes");
        w.int(@intCast(bytes));
        w.key("planned");
        w.boolean(planned);
        a.send(&w);
    }
    fn experts(raw: *anyopaque, all: u32, used: u32) void {
        const a: *App = @ptrCast(@alignCast(raw));
        var w = a.start("experts");
        w.key("all");
        w.int(all);
        w.key("used");
        w.int(used);
        a.send(&w);
    }
    fn stop(raw: *anyopaque) bool {
        const a: *App = @ptrCast(@alignCast(raw));
        if (a.cancelled or a.broken) return true;
        const now = a.host.nowNs();
        if (!a.input_open or now -% a.last_look < 50 * std.time.ns_per_ms) return false;
        a.last_look = now;
        while (a.host.tryRead(a.typed[a.typed_len..]) catch null) |n| {
            if (n == 0) {
                a.input_open = false;
                break;
            }
            a.typed_len += n;
            while (std.mem.indexOfScalar(u8, a.typed[0..a.typed_len], '\n')) |end| {
                var r = pull.Reader.init(a.typed[0..end]);
                if (r.next().kind == .begin_object) if (r.findKey("op")) |t| if (std.mem.eql(u8, r.str(t), "cancel")) {
                    a.cancelled = true;
                };
                std.mem.copyForwards(u8, &a.typed, a.typed[end + 1 .. a.typed_len]);
                a.typed_len -= end + 1;
            }
            if (a.typed_len == a.typed.len) a.typed_len = 0;
            if (a.cancelled) break;
        }
        return a.cancelled;
    }

    fn listTypes(a: *App) void {
        for (std.enums.values(mix.Quality)) |q| {
            var w = a.start("type");
            w.field("name", q.label());
            w.key("bits_x100");
            w.int(@intFromFloat(@round(q.bits() * 100)));
            w.key("needs_imatrix");
            w.boolean(q.needsImportance());
            w.key("available");
            w.boolean(true);
            a.send(&w);
        }
        for (mix.unavailable) |m| {
            var w = a.start("type");
            w.field("name", m.label);
            w.key("available");
            w.boolean(false);
            w.field("reason", m.reason);
            a.send(&w);
        }
    }
};

var app: App = undefined;
var arg_bytes: [32768]u8 = undefined;

pub fn main(init: std.process.Init) !void {
    app = .{ .host = stdio.Host.open() catch std.process.exit(3) };
    std.process.exit(run(init) catch |err| blk: {
        app.fail(@errorName(err), "The arguments could not be read.", "");
        break :blk 3;
    });
}

fn run(init: std.process.Init) !u8 {
    // Arguments are copied: the iterator uses one buffer again and again.
    var buffer: [32768]u8 = undefined;
    var argv = process.Argv_Iterator.init(init.minimal.args.vector, &buffer);
    _ = try argv.next();
    var words = model_export.Storage.init(&arg_bytes);
    var o = job.Options{ .source = "", .output = "", .name = "" };
    var qualities: [32]mix.Quality = undefined;
    var n_types: usize = 0;
    var memory: usize = 1024;
    while (try argv.next()) |raw| {
        const arg = try words.copy(raw);
        const Flag = struct { []const u8, *bool, bool };
        const flags = [_]Flag{
            .{ "--no-mtp", &o.drop_extra, true }, .{ "--requantize", &o.requantize, true },
            .{ "--replace", &o.replace, true },   .{ "--fresh", &o.@"resume", false },
            .{ "--no-verify", &o.verify, false }, .{ "--plan", &o.plan_only, true }, .{ "--matrix-later", &o.matrix_later, true },
        };
        const known = for (flags) |f| {
            if (std.mem.eql(u8, arg, f[0])) {
                f[1].* = f[2];
                break true;
            }
        } else false;
        if (known) continue;
        if (std.mem.eql(u8, arg, "--list-types")) {
            app.listTypes();
            return 0;
        }
        if (std.mem.eql(u8, arg, "--help")) {
            try app.host.write(usage);
            return 0;
        }
        const value = try words.copy(try argv.next() orelse return wrong("This argument needs a value, or is not known.", arg));
        if (std.mem.eql(u8, arg, "--source")) {
            o.source = value;
        } else if (std.mem.eql(u8, arg, "--out")) {
            o.output = value;
        } else if (std.mem.eql(u8, arg, "--name")) {
            o.name = value;
        } else if (std.mem.eql(u8, arg, "--adapter")) {
            o.adapter = value;
        } else if (std.mem.eql(u8, arg, "--imatrix")) {
            o.importance = value;
        } else if (std.mem.eql(u8, arg, "--leave-out")) {
            o.leave_out = number(value) orelse return wrong("This is not a number.", value);
        } else if (std.mem.eql(u8, arg, "--experts")) {
            o.expert_report = value;
        } else if (std.mem.eql(u8, arg, "--method")) {
            const names = [_]struct { []const u8, job.Method }{ .{ "gguf", .gguf }, .{ "merged", .merged }, .{ "adapter-gguf", .adapter_gguf }, .{ "adapter", .adapter }, .{ "npu", .npu } };
            o.method = for (names) |m| {
                if (std.mem.eql(u8, value, m[0])) break m[1];
            } else return wrong("Methods are gguf, merged, adapter-gguf, adapter and npu.", value);
        } else if (std.mem.eql(u8, arg, "--type")) {
            var it = std.mem.splitScalar(u8, value, ',');
            while (it.next()) |t| {
                const q = mix.Quality.fromLabel(t) orelse {
                    for (mix.unavailable) |m| if (std.ascii.eqlIgnoreCase(m.label, t)) return wrong(m.reason, t);
                    return wrong("This type is not known; --list-types shows all.", t);
                };
                if (std.mem.indexOfScalar(mix.Quality, qualities[0..n_types], q) != null) continue;
                qualities[n_types] = q;
                n_types += 1;
            }
        } else if (std.mem.eql(u8, arg, "--weights")) {
            o.small = model_export.small_formats.Kind.fromLabel(value);
            o.weights = if (o.small != null or std.ascii.eqlIgnoreCase(value, "keep")) null else (mix.Quality.fromLabel(value) orelse return wrong("Weights are f16, bf16, f32, keep, or one of the kinds in 8 and 4 bits that --help shows.", value)).base();
        } else if (std.mem.eql(u8, arg, "--split-mb")) {
            o.split_bytes = (number(value) orelse return wrong("This is not a number.", value)) * 1_000_000;
        } else if (std.mem.eql(u8, arg, "--threads")) {
            o.threads = number(value) orelse return wrong("This is not a number.", value);
        } else if (std.mem.eql(u8, arg, "--memory-mb")) {
            memory = number(value) orelse return wrong("This is not a number.", value);
        } else return wrong("This argument is not known.", arg);
    }
    if (o.source.len == 0 or o.output.len == 0 or o.name.len == 0) return wrong("--source, --out and --name are needed; --help shows all.", "");
    if (memory < 128 or memory > 1 << 20) return wrong("Working memory is 128 MB or more.", "--memory-mb");
    if (n_types == 0) {
        qualities[0] = if (o.method == .adapter_gguf) .q8_0 else .q4_k_m;
        n_types = 1;
    }
    o.qualities = qualities[0..n_types];
    var region = page_region.reserve(memory << 20) catch {
        app.fail("NoMemory", "The working memory could not be had; try a smaller --memory-mb.", "");
        return 1;
    };
    defer region.close();
    const began = app.host.nowNs();
    var space = model_export.Storage.init(region.bytes);
    var j = job.Job.init(o, &space, .{ .context = &app, .report = &App.report, .note = &App.note, .output = &App.output, .stop = &App.stop, .experts = &App.experts });
    j.run() catch |err| {
        if (err == error.Cancelled) {
            var w = app.start("cancelled");
            app.send(&w);
            return 2;
        }
        app.fail(@errorName(err), job.describe(err), j.trouble);
        return 1;
    };
    var w = app.start("done");
    w.key("ms");
    w.int(@intCast((app.host.nowNs() - began) / std.time.ns_per_ms));
    app.send(&w);
    return 0;
}

fn number(text: []const u8) ?u32 {
    const v = std.fmt.parseInt(u32, text, 10) catch return null;
    return if (v == 0) null else v;
}
fn wrong(message: []const u8, about: []const u8) u8 {
    app.fail("WrongArguments", message, about);
    return 3;
}
