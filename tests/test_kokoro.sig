//! Text to phonemes without the published files: a language pack of a few
//! words, made here, with wanted phonemes from misaki. The whole lexicon and
//! the network are tested by test_kokoro_model.sig.
const std = @import("std");
const kokoro = @import("tts_kokoro");

const gold =
    \\{"the":"ði","cat":"kˈæt","read":{"DEFAULT":"ɹˈid","VBD":"ɹˈɛd"},"book":"bˈʊk","two":"tˈu","dollar":"dˈɑləɹ",
    \\"cent":"sˈɛnt","and":"ænd","live":{"DEFAULT":"lˈIv","VERB":"lˈɪv"},"apple":"ˈæpᵊl","five":"fˈIv","U":"jˈu","S":"ˈɛs",
    \\"twenty":"twˈɛnti","to":"tu","want":"wˈɑnt","hour":"ˈWəɹ","go":"ɡˈO","caf\u00e9":"kæfˈA","will":"wɪl","yesterday":"jˈɛstəɹdˌA"}
;
const silver =
    \\{"wizard":"wˈɪzəɹd","cat":"nˈO"}
;
/// One feature decides: after "will" a word is a verb.
const weights =
    \\{"bias":{"NN":0.5},"i-1 word will":{"VB":3.0},"i-1 word yesterday":{"VBD":3.0}}
;
const classes =
    \\{"the":"DT","to":"TO","and":"CC","will":"MD","yesterday":"NN","I":"PRP"}
;

var builder_memory: [16 << 20]u8 align(64) = undefined;
var pack_memory: [64 << 10]u8 align(64) = undefined;
var mutated: [64 << 10]u8 align(64) = undefined;
var work: [36 << 20]u8 align(64) = undefined;
var engine: kokoro.Engine = undefined;
var checks: usize = 0;

fn expect(ok: bool) !void {
    checks += 1;
    if (!ok) return error.KokoroContractFailed;
}

fn say(sentence: []const u8, want: []const u8) !void {
    var printed: [1024]u8 = undefined;
    const got = kokoro.phonemes.print(try engine.pronounce(sentence, &work), &printed);
    checks += 1;
    if (std.mem.eql(u8, got, want)) return;
    std.debug.print("{s}\n  got  {s}\n  want {s}\n", .{ sentence, got, want });
    return error.WrongPhonemes;
}

pub fn main(init: std.process.Init) !void {
    var builder = try kokoro.pack.Builder.init(&builder_memory);
    const no_network = "\x02\x00\x00\x00\x00\x00\x00\x00{}";
    const pack = try builder.build(.{ .gold = gold, .silver = silver, .tagger_weights = weights, .tagger_words = classes, .network = no_network }, &pack_memory);
    // Only the pack is there, so only `pronounce` can run.
    engine.isa = .portable;
    engine.language = try kokoro.table.Pack.open(pack);
    engine.network = .{ .file = undefined, .tensors = &.{} };

    try say("The cat, the apple.", "ðə kˈæt, ði ˈæpᵊl.");
    try say("books cats", "bˈʊks kˈæts");
    // The class of the word picks its sound.
    try say("will read, yesterday read", "wɪl ɹˈid, jˈɛstəɹdˌA ɹˈɛd");
    try say("two books", "tˈu bˈʊks");
    try say("wizards", "wˈɪzəɹdz");
    try say("$5.20", "fˈIv dˈɑləɹz ænd twˈɛnti sˈɛnts");
    try say("22 wanted to go", "twˈɛnti tˈu wˈɑntᵻd tə ɡˈO");
    try say("the US", "ðə jˌuˈɛs");
    // No lexicon entry, and no network to guess one.
    try expect(engine.pronounce("zylqor", &work) == error.BadModel);

    // A damaged pack is refused, or read without leaving its memory.
    var random: std.Random.DefaultPrng = .init(3);
    for (0..pack.len) |length| try expect(kokoro.table.Pack.open(pack[0..length]) == error.BadLanguage);
    for (0..20_000) |_| {
        @memcpy(mutated[0..pack.len], pack);
        for (0..3) |_| mutated[random.random().uintLessThan(usize, pack.len)] = random.random().int(u8);
        engine.language = kokoro.table.Pack.open(mutated[0..pack.len]) catch continue;
        _ = engine.pronounce("The cat will read two books to the wizard; $5.20!", &work) catch {};
        checks += 1;
    }

    try expect(engine.init("not a model", pack) == error.BadModel);
    try expect(kokoro.Voice.parse(pack) == error.BadVoice);
    var line: [96]u8 = undefined;
    try std.Io.File.stdout().writeStreamingAll(init.io, try std.fmt.bufPrint(&line, "PASS Kokoro text: {d} checks\n", .{checks}));
}
