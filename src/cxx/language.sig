//! @zpm/cxx: C, Objective-C and blocks in the front end of C++: which words are keywords, which
//! only say something to a reader, and what the feature tests answer.
//!
//! The lexer's table is C++'s. For C the words that C does not have become names again; the
//! nullability words are dropped before the parser sees them, and without ARC (objects counted by
//! the compiler) `__bridge` as well.

const std = @import("std");
const base = @import("base.sig");
const lex = @import("lex.sig");
const features = @import("features.sig");
const testkit = @import("testkit.sig");

const Error = base.Error;
const Options = features.Options;

/// Words of C++ only.
const cxx_words = [_][]const u8{
    "and",       "and_eq",           "bitand",   "bitor",       "compl",        "not",       "not_eq",   "or",        "or_eq",    "xor",      "xor_eq",
    "catch",     "char8_t",          "char16_t", "char32_t",    "class",        "concept",   "consteval", "constinit", "const_cast", "co_await", "co_return",
    "co_yield",  "decltype",         "delete",   "dynamic_cast", "explicit",    "export",    "friend",   "mutable",   "namespace", "new",     "noexcept",
    "operator",  "private",          "protected", "public",     "reinterpret_cast", "requires", "static_cast", "template", "this",   "throw",    "try",
    "typeid",    "typename",         "using",    "virtual",     "wchar_t",
};
/// Those that C has since C23.
const new_words = [_][]const u8{ "alignas", "alignof", "bool", "constexpr", "false", "nullptr", "static_assert", "thread_local", "true" };

/// Says nothing about the program that runs.
const silent = [_][]const u8{ "_Nonnull", "_Nullable", "_Nullable_result", "_Null_unspecified", "__nonnull", "__nullable", "__null_unspecified", "__kindof" };
/// How an object changes its owner in a cast: only ARC asks.
const owners = [_][]const u8{ "__bridge", "__bridge_transfer", "__bridge_retained" };

/// Makes the words of `symbols` those of the language in `o`.
pub fn words(symbols: *base.Symbols, o: *const Options) Error!void {
    for (silent) |w| try set(symbols, w, .dropped);
    if (!o.arc) for (owners) |w| try set(symbols, w, .dropped);
    try set(symbols, "__auto_type", .kw_auto);
    if (!o.c) return;
    for (cxx_words) |w| try set(symbols, w, .ident);
    if (o.standard < 23) for (new_words) |w| try set(symbols, w, .ident);
    try set(symbols, "_Bool", .kw_bool);
    try set(symbols, "restrict", .kw___restrict);
    for ([_][]const u8{ "typeof", "typeof_unqual", "__typeof_unqual", "__typeof_unqual__" }) |w| try set(symbols, w, .kw___typeof__);
}

fn set(symbols: *base.Symbols, word: []const u8, kind: lex.Kind) Error!void {
    symbols.list.at(try symbols.intern(word)).kind = kind;
}

/// `__has_feature` for what is not C++. Null: ask the table of C++.
pub fn hasFeature(o: *const Options, name: []const u8) ?bool {
    const eql = std.mem.eql;
    if (eql(u8, name, "blocks")) return o.blocks;
    for ([_][]const u8{ "nullability", "assume_nonnull", "enumerator_attributes", "attribute_deprecated_with_message", "attribute_unavailable_with_message", "attribute_availability", "attribute_availability_with_message" }) |f| if (eql(u8, name, f)) return true;
    if (std.mem.startsWith(u8, name, "objc_")) {
        if (!o.objc) return false;
        if (eql(u8, name, "objc_arc")) return o.arc;
        if (eql(u8, name, "objc_weak") or eql(u8, name, "objc_arc_weak")) return o.arc or o.weak;
        for ([_][]const u8{
            "objc_nonfragile_abi",      "objc_bool",            "objc_instancetype",     "objc_fixed_enum",          "objc_generics",       "objc_generics_variance",
            "objc_kindof",              "objc_class_property",   "objc_array_literals",      "objc_dictionary_literals", "objc_boxed_expressions",
            "objc_subscripting",        "objc_property_explicit_atomic", "objc_default_synthesize_properties", "objc_protocol_qualifier_mangling",
        }) |f| if (eql(u8, name, f)) return true;
        return false;
    }
    if (!o.c) return null;
    for ([_][]const u8{ "c_alignas", "c_alignof", "c_atomic", "c_static_assert", "c_thread_local", "c_generic_selections", "tls" }) |f| if (eql(u8, name, f)) return true;
    return false;
}

/// The macros that differ from those of C++. `mac_x86`: `BOOL` is a character there.
pub fn predefined(o: *const Options, mac: bool, mac_x86: bool, w: *std.Io.Writer) std.Io.Writer.Error!void {
    if (o.c and o.old != .c90) try w.print("#define __STDC_VERSION__ {s}\n", .{if (o.standard >= 23) "202311L" else if (o.standard >= 17) "201710L" else if (o.old == .c99) "199901L" else "201112L"});
    // Where they stand is where they are read: C has no default arguments.
    if (o.c) try w.writeAll("#define __builtin_LINE() __LINE__\n#define __builtin_FILE() __FILE__\n#define __builtin_FUNCTION() __func__\n");
    // Whatever follows the list says nothing.
    if (o.c) try w.writeAll("#define __builtin_c23_va_start(l, ...) __builtin_va_start(l)\n#define __STDC_EMBED_NOT_FOUND__ 0\n#define __STDC_EMBED_FOUND__ 1\n#define __STDC_EMBED_EMPTY__ 2\n");
    if (o.blocks) try w.writeAll("#define __BLOCKS__ 1\n#define __block __attribute__((__blocks__(byref)))\n");
    // Attributes say who owns an object; decl.sig reads them.
    if (o.arc) {
        try w.writeAll("#undef __strong\n#undef __weak\n#undef __unsafe_unretained\n");
        inline for (.{ .{ "strong", "strong" }, .{ "weak", "weak" }, .{ "autoreleasing", "autoreleasing" }, .{ "unsafe_unretained", "none" } }) |x| {
            try w.writeAll("#define __" ++ x[0] ++ " __attribute__((objc_ownership(" ++ x[1] ++ ")))\n");
        }
    } else if (o.objc) {
        if (!mac) try w.writeAll("#define __weak __attribute__((objc_gc(weak)))\n#define __strong\n#define __unsafe_unretained\n");
        try w.writeAll("#define __autoreleasing\n");
    }
    if (!o.objc) return;
    try w.writeAll("#define __OBJC__ 1\n#define OBJC_NEW_PROPERTIES 1\n#define IBOutlet __attribute__((iboutlet))\n#define IBOutletCollection(x) __attribute__((iboutletcollection(x)))\n#define IBAction void)__attribute__((ibaction)\n#define IBInspectable\n#define IB_DESIGNABLE\n");
    if (mac) {
        try w.print("#define __OBJC2__ 1\n#define __OBJC_BOOL_IS_BOOL {d}\n", .{@intFromBool(!mac_x86)});
    } else try w.writeAll("#define __OBJC2__ 1\n#define __OBJC_GNUSTEP_RUNTIME_ABI__ 20\n#define __OBJC_BOOL_IS_BOOL 0\n");
}

test "words of C" {
    var a: base.Arena = .{ .mem = &testkit.memory };
    var symbols: base.Symbols = try .init(&a, 2000, 20_000);
    try words(&symbols, &.{ .c = true, .standard = 17 });
    const kind = struct {
        fn of(s: *base.Symbols, w: []const u8) !lex.Kind {
            return s.list.at(try s.intern(w)).kind;
        }
    }.of;
    try std.testing.expectEqual(lex.Kind.ident, try kind(&symbols, "class"));
    try std.testing.expectEqual(lex.Kind.ident, try kind(&symbols, "bool"));
    try std.testing.expectEqual(lex.Kind.ident, try kind(&symbols, "xor"));
    try std.testing.expectEqual(lex.Kind.kw_bool, try kind(&symbols, "_Bool"));
    try std.testing.expectEqual(lex.Kind.kw___restrict, try kind(&symbols, "restrict"));
    try std.testing.expectEqual(lex.Kind.dropped, try kind(&symbols, "_Nullable"));
    try std.testing.expectEqual(lex.Kind.dropped, try kind(&symbols, "__bridge"));
    try std.testing.expect(hasFeature(&.{ .objc = true, .arc = true }, "objc_arc").?);
    try std.testing.expect(!hasFeature(&.{ .c = true }, "cxx_lambdas").?);
    try std.testing.expectEqual(@as(?bool, null), hasFeature(&.{}, "cxx_lambdas"));
}
