//! Chat models of the Llama family as a child process: the protocol of
//! src/core/engine_protocol.sig on standard input and output, logs on
//! standard error.
//!
//!   decoder_engine --model PATH [options]
//!
//! PATH is a GGUF file, the first of its parts, or a folder with config.json,
//! tokenizer.json and safetensors as models are published.
//!
//!   --round T            what the weights of such a folder are rounded to in
//!                        memory: f16, q8_0, q6_k, q5_k_m, q4_k_m or another
//!                        type of the exporter (f16)
//!   --context N          tokens of a conversation (4096)
//!   --parallel N         answers written at once, each with all of the
//!                        context, so that their memory adds up (1, up to 64)
//!   --threads N          of the processor (8, up to 32)
//!   --card MB            how much of each NVIDIA card may be taken; 0 leaves
//!                        them alone (what is free)
//!   --cards A,B          which of them, by their number in the driver's list
//!                        or as luid:HEX, Windows' number, and on Linux as
//!                        GPU-..., what nvidia-smi -L calls it: the first gets
//!                        the first layers (the one with the most free memory,
//!                        and more only when the model needs them). A card
//!                        named twice counts as two; that is for tests
//!   --card-shares X,Y    how the layers are shared among the cards that were
//!                        named, as 70,30 (by their free memory)
//!   --each-layer         splits every layer over the cards in place of giving
//!                        each card whole layers: for models without experts.
//!                        Without --card-shares the pieces are alike. All
//!                        cards then work on a word at the same time; with one
//!                        card it changes nothing
//!   --meet-in-memory     for tests: what the pieces give is added up in
//!                        system memory, also when the cards can copy from
//!                        each other
//!   --card-layers N      how many layers may go there in all (as many as fit)
//!   --experts-on-processor N  of a model made of experts: those of its first
//!                        N layers stay with the processor, while the rest of
//!                        these layers may go to the card, so that more layers
//!                        fit there (0)
//!   --cache-type T       f16, q8 or q4: numbers of the memory of what was
//!                        read (f16)
//!   --keep-back N        of models whose layers keep only a window of the
//!                        text (Muse): so many tokens can a conversation go
//!                        back without being read again (4096)
//!   --batch N            tokens of a prompt read at once (512, up to 1216; the processor
//!                        reads at most 128)
//!   --shared-batch N     and how many between two tokens of answers that are
//!                        written meanwhile: fewer keep those answers even,
//!                        more read the prompt sooner (128; 32 on the
//!                        processor)
//!   --line-mb N          a request may be so many megabytes long, up to 32: a
//!                        long conversation is more than one. More than 1
//!                        take about 20 MB of system memory for each (1)
//!   --lora PATH          an adapter: a GGUF file, or a folder with
//!                        adapter_model.safetensors; up to 8 times
//!   --lora-strength X    of the adapter named last (1)
//!   --template FILE      a chat template in place of the model's own
//!   --hearing PATH       a GGUF (mmproj) that lets the model hear: Voxtral's.
//!                        It works on the processor and takes about 1.4 GB of
//!                        system memory; a WAVE file is then a part of a
//!                        message, see `Picture` in engine_protocol.sig
//!   --load WAY           mapped, read or locked: the weights the processor
//!                        needs stay in the file's pages, are copied, or are
//!                        held in memory (mapped)
//!   --cache-dir FOLDER   keeps what was read there, for the next start
//!   --cache-disk MB      how much of it (10240)
//!   --look-up            guesses the next tokens from what stands in the
//!                        conversation already; the answers stay the same
//!   --draft PATH         guesses them with a small model that has the same
//!                        tokens, or with a head made for this one, of
//!                        the kind EAGLE-3 or DSpark: a folder, or the
//!                        GGUF that export_model makes of it. Or the GGUF of
//!                        a DFlash-2 drafter, which guesses up to 15 at once,
//!                        for all answers that are being written together
//!   --draft-card-layers N  how many of its layers may go to the card (all); a
//!                        drafter goes there whole, or with 0 not at all
//!   --draft-cache-type T   f16, q8 or q4: its memory of what was read (f16)
//!   --guesses N          tokens guessed at once (8, up to 16); only as many
//!                        are read as pay by the measured times
//!   --guess-always       for tests: all of them are
//!   --serve              made for many answers at once, on cards that hold all
//!                        layers: a pass has the next token of every answer
//!                        and pieces of up to 16 prompts, shared alike among
//!                        the accounts that wait (`account` of a request), and
//!                        the likeliest words are found on the card. What is
//!                        faster for so many rows is measured at the start.
//!                        The way of rounding then depends on how many rows a
//!                        pass has, so that an answer may differ in rare
//!                        words with what else is going on, and a seed gives
//!                        other words than without. What a conversation of the
//!                        same account has read of the same beginning is
//!                        copied. Not for diffusion models, recordings, heads
//!                        that guess (EAGLE-3, DSpark) or --each-layer: the
//!                        note serve_not_used says so. There is no view of
//!                        what happens in the model
//!   --pool MB|all        with --serve: conversations share so much of the
//!                        card's memory, each as long as it is, instead of
//!                        having all of --context for itself. All: what the
//!                        model leaves. When it is full, conversations that
//!                        are over go, then the youngest answer waits
//!   --spin               a core of the processor does nothing but wait for the
//!                        card, which is up to a tenth faster for few
//!                        answers: for machines that do nothing else
//!   --gap MS             with --serve: how long a pass may take while answers
//!                        are written; it sets how much of the prompts goes
//!                        into one (40)
//!   --times N            says after every N passes on standard error how many
//!                        milliseconds each kind of kernel took on the first
//!                        card, for a pass. It costs some time itself
//!
//! Diffusion models (SDAR) fill in blocks of tokens over several rounds; the
//! answers come as `block` events while they are made. For them only:
//!
//!   --block N            tokens of a block: 4, 8, 16, 32 or 64. It is what the
//!                        model was trained with (what its file says as
//!                        qwen3.block_size, or its name, as -b32, and else 4)
//!   --block-rounds N     at most so many rounds for a block; fewer are faster
//!                        and guess more (as many as it has tokens)
//!   --block-sure X       tokens with a larger probability than this stay in
//!                        the round they come up, however many (0.85)
//!
//!   decoder_engine --check-template FILE
//!
//! says whether a chat template works, without a model.
//!
//!   decoder_engine --show-template PATH
//!
//! says what the chat template of a model is, a file or a folder, without
//! loading it. Both answer with one line and end; see `Template` in
//! engine_protocol.sig.
//!
//! It ends when its input ends; on Linux also at SIGTERM, in the same way once
//! the model is loaded. tools/decoder_linux.sh builds it for Linux.
const std = @import("std");
const builtin = @import("builtin");
const process = @import("sig_process");
const protocol = @import("engine_protocol");
const stdio = @import("engine_stdio");
const kernels = @import("tts_kokoro").kernels;
const decoder = @import("decoder");
const engine = decoder.engine;
const Server = @import("decoder_server.sig").Server;

var server: Server = undefined;
var it: engine.Engine = .{};
var small: engine.Engine = .{};
var ears: decoder.ears.Ears = undefined;
var codec: engine.Codec = .{ .text = &it.text };
var host: stdio.Host = undefined;
var line: [64 << 10]u8 = undefined;

fn say(event: protocol.Event) !void {
    try host.write(try protocol.writeEvent(&line, event));
}
fn wrong(message: []const u8) noreturn {
    std.debug.print("decoder_engine: {s}\n", .{message});
    std.process.exit(2);
}
const Progress = struct {
    pub fn at(_: Progress, fraction: f32) !void {
        try say(.{ .loading = fraction });
    }
};
fn failed(message: []const u8) !u8 {
    std.debug.print("decoder_engine: {s}\n", .{message});
    try say(.{ .failed = .{ .id = null, .code = protocol.code.load_failed, .message = message } });
    return 1;
}

fn tell(template: []const u8) !u8 {
    host.write(protocol.writeTemplate(&Given.answer, .{ .thinking = it.chat.thinks(), .tools = it.chat.usesTools(), .text = template }) catch return failed("the chat template is too long or not text")) catch return 1;
    return 0;
}

const Given = struct {
    var argument: [32768]u8 = undefined;
    var kept: [64 << 10]u8 = undefined;
    var used: usize = 0;
    var template: [512 << 10]u8 = undefined;
    var rooms: [6 << 20]u8 = undefined;
    var answer: [protocol.max_line + 1]u8 = undefined;
    var adapters: [engine.most_adapters]engine.Options.Given = undefined;

    fn keep(text: []const u8) []const u8 {
        if (text.len > kept.len - used) wrong("the arguments are too long");
        @memcpy(kept[used..][0..text.len], text);
        used += text.len;
        return kept[used - text.len .. used];
    }
    fn number(text: []const u8, comptime name: []const u8) usize {
        return std.fmt.parseInt(u32, text, 10) catch wrong(name ++ " takes a number");
    }
};

pub fn main(init: std.process.Init) !u8 {
    host = try .open();
    host.endAtSignal();
    var path: []const u8 = "";
    var template: []const u8 = "";
    var only_check = false;
    var only_show = false;
    var gap: usize = 40;
    var adapters: usize = 0;
    var draft: engine.Options.Draft = .{ .engine = &small, .path = "" };
    var way: decoder.blocks.Way = .{};
    var options: engine.Options = .{ .threads = @min(8, std.Thread.getCpuCount() catch 1) };
    var args = process.Argv_Iterator.init(init.minimal.args.vector, &Given.argument);
    _ = try args.next();
    while (try args.next()) |name| {
        const Option = enum { pool, model, context, parallel, threads, card, cards, @"card-shares", @"each-layer", @"meet-in-memory", @"card-layers", @"experts-on-processor", @"cache-type", @"keep-back", batch, @"shared-batch", @"line-mb", lora, @"lora-strength", template, @"check-template", @"show-template", load, round, @"cache-dir", @"cache-disk", @"look-up", draft, hearing, @"draft-card-layers", @"draft-cache-type", guesses, @"guess-always", block, @"block-rounds", @"block-sure", exact, serve, spin, gap, times };
        if (!std.mem.startsWith(u8, name, "--")) wrong("an option begins with --");
        const option = std.meta.stringToEnum(Option, name[2..]) orelse wrong("unknown option");
        if (option == .exact) {
            options.exact = true;
            continue;
        }
        if (option == .serve) {
            options.serve = true;
            continue;
        }
        if (option == .spin) {
            options.spin = true;
            continue;
        }
        if (option == .@"guess-always") {
            options.guess_always = true;
            continue;
        }
        if (option == .@"each-layer") {
            options.cards.each_layer = true;
            continue;
        }
        if (option == .@"meet-in-memory") {
            options.cards.in_memory = true;
            continue;
        }
        if (option == .@"look-up") {
            options.look_up = true;
            continue;
        }
        const value = try args.next() orelse wrong("an option needs a value");
        switch (option) {
            .model => path = Given.keep(value),
            .@"show-template" => {
                path = Given.keep(value);
                only_show = true;
            },
            .context => options.context = Given.number(value, "--context"),
            .parallel => options.slots = Given.number(value, "--parallel"),
            .threads => options.threads = Given.number(value, "--threads"),
            .card => options.card = @as(u64, Given.number(value, "--card")) << 20,
            .cards => options.cards.readNames(value) catch wrong(if (builtin.os.tag == .windows) "--cards takes up to 8 numbers of cards with commas between them, or luid: and Windows' number" else "--cards takes up to 8 numbers of cards with commas between them, or GPU- and the rest as nvidia-smi -L shows it"),
            .@"card-shares" => options.cards.readShares(value) catch wrong("--card-shares takes numbers with commas between them that are not all 0"),
            .@"card-layers" => options.card_layers = Given.number(value, "--card-layers"),
            .@"experts-on-processor" => options.experts_here = Given.number(value, "--experts-on-processor"),
            .@"cache-type" => options.kind = std.meta.stringToEnum(@TypeOf(options.kind), value) orelse wrong("--cache-type is f16, q8 or q4"),
            .@"keep-back" => options.spare = Given.number(value, "--keep-back"),
            .batch => options.batch = Given.number(value, "--batch"),
            .@"shared-batch" => options.shared_batch = Given.number(value, "--shared-batch"),
            .@"line-mb" => {
                options.line_mb = Given.number(value, "--line-mb");
                if (options.line_mb < 1 or options.line_mb > 32) wrong("--line-mb is from 1 to 32");
            },
            .lora => {
                if (adapters == Given.adapters.len) wrong("at most 8 adapters can be loaded");
                Given.adapters[adapters] = .{ .path = Given.keep(value) };
                adapters += 1;
            },
            .@"lora-strength" => {
                if (adapters == 0) wrong("--lora-strength comes after its --lora");
                const x = std.fmt.parseFloat(f32, value) catch wrong("--lora-strength takes a number");
                if (!(@abs(x) <= 100)) wrong("--lora-strength is too large");
                Given.adapters[adapters - 1].strength = x;
            },
            .template, .@"check-template" => {
                template = Given.keep(value);
                only_check = option == .@"check-template";
            },
            .load => options.weights = std.meta.stringToEnum(engine.Options.Weights, value) orelse wrong("--load is mapped, read or locked"),
            .round => options.round = decoder.folder.Round.fromLabel(value) orelse wrong("--round is a type of weights, as q4_k_m"),
            .@"cache-dir" => options.shelf = Given.keep(value),
            .@"cache-disk" => options.shelf_bytes = @as(u64, Given.number(value, "--cache-disk")) << 20,
            .hearing => options.hearing = .{ .ears = &ears, .path = Given.keep(value) },
            .draft => draft.path = Given.keep(value),
            .@"draft-card-layers" => draft.card_layers = Given.number(value, "--draft-card-layers"),
            .@"draft-cache-type" => draft.kind = std.meta.stringToEnum(@TypeOf(draft.kind), value) orelse wrong("--draft-cache-type is f16, q8 or q4"),
            .pool => options.pool = if (std.mem.eql(u8, value, "all")) std.math.maxInt(u64) else @as(u64, Given.number(value, "--pool")) << 20,
            .gap => {
                gap = Given.number(value, "--gap");
                if (gap == 0) wrong("--gap is at least 1");
            },
            .times => options.times = Given.number(value, "--times"),
            .guesses => options.ahead = Given.number(value, "--guesses"),
            .block => {
                way.length = Given.number(value, "--block");
                if (!decoder.blocks.possible(way.length)) wrong("--block is 2, 4, 8, 16, 32 or 64");
            },
            .@"block-rounds" => {
                way.rounds = Given.number(value, "--block-rounds");
                if (way.rounds == 0) wrong("--block-rounds is at least 1");
            },
            .@"block-sure" => {
                way.sure = std.fmt.parseFloat(f32, value) catch wrong("--block-sure takes a number");
                if (!(way.sure >= 0 and way.sure <= 1)) wrong("--block-sure is from 0 to 1");
            },
            .exact, .serve, .spin, .@"look-up", .@"guess-always", .@"each-layer", .@"meet-in-memory" => unreachable,
        }
    }
    options.blocks = way;
    if (draft.path.len > 0) options.draft = draft;
    if (options.ahead < 1 or options.ahead > decoder.guess.most) wrong("--guesses is from 1 to 16");
    if (!options.cards.fits()) wrong("--card-shares needs a number for each of --cards");
    options.adapters = Given.adapters[0..adapters];
    if (template.len > 0) options.template = std.Io.Dir.cwd().readFile(init.io, template, &Given.template) catch return failed("the file with the chat template can not be read");
    if (options.template) |t| if (t.len == Given.template.len) return failed("the chat template is too long");
    if (only_show) {
        // Room for a tokenizer_config.json with many tokens.
        const room = decoder.reserve(32 << 20) catch return failed("there is not enough memory");
        const text = it.templateOf(init.io, path, room.bytes) orelse return failed(it.problem());
        it.chat.source = text;
        return tell(text);
    }
    if (only_check) {
        it.chat.open(options.template.?, &Given.rooms);
        var why: [500]u8 = undefined;
        if (it.chat.wrong(&why)) |message| return failed(message);
        return tell("");
    }
    if (path.len == 0) wrong("--model is missing");
    if (options.context < 16) wrong("--context is too small");
    if (options.slots < 1 or options.slots > engine.most_slots) wrong("--parallel is from 1 to 64");
    if (options.batch < 1) wrong("--batch is too small");
    options.threads = std.math.clamp(options.threads, 1, 32);
    // The build takes what the processor it was made on can do.
    const wide = builtin.cpu.arch == .x86_64 and std.Target.x86.featureSetHas(builtin.cpu.features, .avx2);
    if (wide and kernels.Isa.detect() == .portable) return failed("this program needs a processor with AVX2");
    const start = host.nowNs();
    try say(.{ .loading = 0 });
    it.open(init.io, path, options, Progress{}) catch return failed(it.problem());

    const plan = &it.decoder.plan;
    var region = decoder.reserve(Server.bytesFor(plan.slots, plan.context, it.text.texts, options.line_mb)) catch return failed("there is not enough memory for that many answers at once");
    var space: decoder.Storage = .init(region.bytes);
    server.init(&it, &codec, &host, gap, &space, options.line_mb) catch |err| return failed(if (@as(anyerror, err) == error.CardFailed) "the graphics card failed" else "the model can not be run");
    var facts = ready(&options);
    facts.load_ms = (host.nowNs() -| start) / std.time.ns_per_ms;
    try server.emit(.{ .ready = facts });
    server.run() catch |err| {
        std.debug.print("decoder_engine: {s}\n", .{@errorName(err)});
        return 1;
    };
    region.close();
    it.close(init.io);
    return 0;
}

/// What the load came to. `notes` names each way in which it is less than
/// what was asked for or usual.
fn ready(options: *const engine.Options) protocol.Ready {
    const m = &it.model;
    const plan = &it.decoder.plan;
    const card = &it.card;
    const thinks = it.chat.thinks();
    const cache = it.decoder.cacheBytes(m.layers.len - card.layers());
    const made = it.made.bytes.len > 0;
    const in_blocks = it.blocks != null;
    var out: protocol.Ready = .{
        .model = m.name,
        .context = @intCast(plan.context),
        .load_ms = 0,
        .features = .{ .cancel = true, .sampling = true, .thinking = thinks, .tools = it.chat.usesTools(), .thinking_budget = thinks and !in_blocks, .presence_penalty = true, .forms = !in_blocks, .hearing = it.ears != null, .reasoning_effort = it.chat.knowsEffort(), .tool_choice = server.demands(), .frequency_penalty = true, .count = true },
        .parallel = @intCast(plan.slots),
        .max_line = @intCast(server.longest),
        .model_context = std.math.lossyCast(u32, m.context),
        .layers = @intCast(m.layers.len),
        .card_layers = @intCast(card.layers()),
        .card = card.name(),
        .cache_type = @tagName(plan.kind),
        .batch = @intCast(it.decoder.batch),
        .shared_batch = @intCast(server.sharedBatch()),
        .block = if (in_blocks) @intCast(plan.block) else 0,
        .load = if (made and options.weights == .mapped) "read" else @tagName(options.weights),
        .rounded = if (made) options.round.label() else "",
        .card_mb = .{ .weights = megabytes(card.used() - card.work() -| cache), .cache = megabytes(cache), .work = megabytes(card.work()) },
        .each_layer = card.each_layer,
        .look_up = it.look_up,
        .guesses = @intCast(plan.ahead),
    };
    if (server.shows()) out.look = layoutOf();
    if (it.draft) |d| out.draft = .{ .name = d.model.name, .layers = @intCast(d.model.layers.len), .card_layers = @intCast(d.card.layers()), .card_mb = megabytes(d.card.used()), .cache_type = @tagName(d.decoder.plan.kind) };
    if (it.ahead) |h| out.draft = .{ .name = h.name(), .layers = @intCast(h.plan.shape.layers), .card_layers = 0, .card_mb = 0, .cache_type = "f32" };
    if (it.drafter) |x| out.draft = .{ .name = x.title(), .layers = @intCast(x.net.layers.len), .card_layers = if (x.on_card) @intCast(x.net.layers.len) else 0, .card_mb = megabytes(x.cardBytes()), .cache_type = "f16" };
    for (it.adapters[0..it.adapter_count]) |*a| _ = out.adapters.add(.{ .name = a.name(), .strength = a.strength });

    if (card.count > 1) for (card.parts[0..card.count]) |*p| {
        const read = p.cacheBytes();
        _ = out.cards.add(.{ .name = p.card.label(), .layers = @intCast(p.layers.len), .mb = .{ .weights = megabytes(p.used - p.work -| read), .cache = megabytes(read), .work = megabytes(p.work) } });
    };
    for (card.idle[0..card.idle_count]) |*x| _ = out.notes.add(.{ .code = "card_not_used", .value = .{ .name = x.label() }, .reason = x.why });

    if (options.cards.each_layer and !card.each_layer) _ = out.notes.add(.{ .code = "layers_not_split", .value = .{ .number = card.count }, .reason = if (card.undivided.len > 0) card.undivided else "nothing runs on a graphics card" });

    if (options.serve and !server.rounds.on) _ = out.notes.add(.{ .code = "serve_not_used", .value = .{ .number = card.layers() }, .reason = "it needs a model that writes one token after the other, with all layers on cards that hold whole ones, without hearing and without a head that guesses" });
    const on = @min(options.card_layers, m.layers.len);
    if (options.card > 0 and card.layers() < on) _ = out.notes.add(.{ .code = "layers_on_processor", .value = .{ .number = m.layers.len - card.layers() }, .reason = card.why });
    if (options.experts_here > 0) {
        var count: usize = 0;
        for (m.layers.len - card.layers()..m.layers.len) |i| count += @intFromBool(decoder.decoder.expertsHere(m, plan.*, i));
        _ = out.notes.add(.{ .code = "experts_on_processor", .value = .{ .number = count }, .reason = if (m.experts == 0) "this model is not made of experts" else "so many layers of the card have their experts on the processor" });
    }
    if (plan.context < options.context / plan.block * plan.block) _ = out.notes.add(.{ .code = "context_cut", .value = .{ .number = plan.context }, .reason = "the model was made for this many tokens" });
    if (it.own_template) _ = out.notes.add(.{ .code = "template_replaced", .value = .{ .name = "voxtral" }, .reason = "the template in the model's file knows nothing of recordings" });
    if (it.slowType()) |label| _ = out.notes.add(.{ .code = "slow_weights", .value = .{ .name = label }, .reason = "this type is slow on the processor" });
    if (it.decoder.batch < options.batch / plan.block * plan.block and options.batch != (engine.Options{}).batch) _ = out.notes.add(.{ .code = "batch_cut", .value = .{ .number = it.decoder.batch }, .reason = "more tokens can not be read at once" });
    if (options.shared_batch > it.decoder.batch) _ = out.notes.add(.{ .code = "shared_batch_cut", .value = .{ .number = it.decoder.batch }, .reason = "it is no more than what is read at once" });
    if (in_blocks and (options.look_up or options.draft != null)) {
        _ = out.notes.add(.{ .code = "guesses_not_used", .value = .{ .number = plan.block }, .reason = "it is a diffusion model, which writes so many tokens at once: there is nothing to guess" });
    } else if ((options.look_up or options.draft != null) and plan.ahead < options.ahead) _ = out.notes.add(.{ .code = "guesses_cut", .value = .{ .number = plan.ahead }, .reason = "so many answers at once leave room for no more" });
    const way = options.blocks.?;
    if (!in_blocks and (way.length > 0 or way.rounds > 0)) _ = out.notes.add(.{ .code = "blocks_not_used", .value = .{ .number = way.length }, .reason = "only diffusion models fill in blocks of tokens" });
    if (it.not_locked > 0) _ = out.notes.add(.{ .code = "not_locked", .value = .{ .number = it.not_locked >> 20 }, .reason = "the system did not let these megabytes be held in memory" });
    return out;
}
/// What it can tell of the work inside the model.
fn layoutOf() protocol.Layout {
    const S = struct {
        const Look = decoder.look;
        var columns: [Look.most_layers + 1]u8 = undefined;
        var names: [120]u8 = undefined;
    };
    const m = &it.model;
    const layers = m.layers.len;
    @memset(S.columns[0..layers], 'a');
    S.columns[layers] = 'h';
    var n: usize = 0;
    for (Server.opsOf(m), 0..) |op, i| n += (std.fmt.bufPrint(S.names[n..], "{s}{s}", .{ if (i == 0) "" else ",", @tagName(op) }) catch unreachable).len;
    // With a piece of every layer on each card none has all heads.
    const heads = !it.card.each_layer;
    return .{
        .columns = S.columns[0 .. layers + 1],
        .ops = S.names[0..n],
        .experts = @intCast(m.experts),
        .active = @intCast(m.experts_used),
        .streams = 1,
        .looks = if (heads) @intCast(Server.looksOf(layers)) else 0,
        .parts = if (heads) decoder.look.form.parts else 0,
        .without = if (heads) "" else "attention",
        .shared = m.family.shared,
        .processor = @intCast(layers - it.card.layers()),
    };
}
fn megabytes(bytes: u64) u32 {
    return @intCast(bytes >> 20);
}
