//! @zpm/cxx: the names that gnu.sig knows, for it and for `__has_builtin` (features.sig).

const std = @import("std");

/// A function of a library that a built-in name calls. The signature has the letters of
/// `features.LibraryFunction` and besides: v void, q void *, p const void *, d double, f float,
/// a va_list; a point at the end: more arguments follow.
pub const Library = struct {
    name: []const u8,
    signature: []const u8,
};

const Group = struct { []const u8, []const u8 };
const libraries = [_]Group{
    .{ "is.", "printf scanf" },
    .{ "iqs.", "fprintf fscanf" },
    .{ "ics.", "sprintf" },
    .{ "iczs.", "snprintf" },
    .{ "iss.", "sscanf" },
    .{ "isa", "vprintf vscanf" },
    .{ "iqsa", "vfprintf vfscanf" },
    .{ "icsa", "vsprintf" },
    .{ "iczsa", "vsnprintf" },
    .{ "issa", "vsscanf" },
    .{ "is", "puts" },
    .{ "isq", "fputs" },
    .{ "iiq", "fputc putc" },
    .{ "zpzzq", "fwrite" },
    .{ "ii", "putchar isalnum isalpha isblank iscntrl isdigit isgraph islower isprint ispunct isspace isupper isxdigit tolower toupper" },
    .{ "zss", "strcspn strspn" },
    .{ "zsz", "strnlen" },
    .{ "ccsz", "strncat stpncpy" },
    .{ "zcsz", "strlcpy strlcat" },
    .{ "ccs", "stpcpy" },
    .{ "cs", "strdup" },
    .{ "csz", "strndup" },
    .{ "iss", "strcasecmp" },
    .{ "issz", "strncasecmp" },
    .{ "csi", "index rindex" },
    .{ "qz", "malloc" },
    .{ "qzz", "calloc aligned_alloc" },
    .{ "qqz", "realloc" },
    .{ "vq", "free" },
    .{ "vi", "exit _exit _Exit" },
    .{ "qqpz", "mempcpy" },
    .{ "qqpiz", "memccpy" },
    .{ "iis.", "__printf_chk" },
    .{ "iqis.", "__fprintf_chk" },
    .{ "icizs.", "__sprintf_chk" },
    .{ "iczizs.", "__snprintf_chk" },
    .{ "iisa", "__vprintf_chk" },
    .{ "iqisa", "__vfprintf_chk" },
    .{ "icizsa", "__vsprintf_chk" },
    .{ "iczizsa", "__vsnprintf_chk" },
    .{ "qqpzz", "__memcpy_chk __memmove_chk __mempcpy_chk" },
    .{ "qqizz", "__memset_chk" },
    .{ "ccsz", "__strcpy_chk __stpcpy_chk __strcat_chk" },
    .{ "ccszz", "__strncpy_chk __strncat_chk __stpncpy_chk" },
    .{ "zcszz", "__strlcpy_chk __strlcat_chk" },
};

/// `base`: what stands behind `__builtin_`.
pub fn library(base: []const u8) ?Library {
    for (libraries) |g| if (isIn(g[1], base)) return .{ .name = base, .signature = g[0] };
    return null;
}

pub const Own = enum {
    // Others under another name, and constants.
    alloca_uninitialized,
    bcmp,
    bzero,
    classify_type,
    dynamic_object_size,
    expect_with_probability,
    finite,
    finitef,
    finitel,
    frob_return_addr,
    inf,
    inff,
    infl,
    memcpy_inline,
    memset_inline,
    object_size,
    powi,
    powif,
    powil,
    unpredictable,
    // Code of their own: state_builtins.sig and variadic.sig.
    dwarf_cfa,
    flt_rounds,
    isfpclass,
    issignaling,
    longjmp,
    ms_va_copy,
    ms_va_end,
    ms_va_start,
    readcyclecounter,
    setjmp,
    stack_address,
    // And here.
    align_down,
    align_up,
    alloca_with_align,
    alloca_with_align_uninitialized,
    debugtrap,
    is_aligned,
    isinf_sign,
    issubnormal,
    iszero,
    __clear_cache,
};
/// Those that have a name for each kind of integer: their parts, and what may stand behind.
const families = [_]struct { []const u8, []const u8 }{
    .{ "clrsb", " l ll" },
    .{ "bitreverse", "8 16 32 64" },
    .{ "rotateleft", "8 16 32 64" },
    .{ "rotateright", "8 16 32 64" },
    .{ "addc", "b s  l ll" },
    .{ "subc", "b s  l ll" },
};
const constants = "huge_valf16 inff16 nanf16 nansf16 huge_valf128 inff128 nanf128 nansf128";
const overflows = "sadd saddl saddll uadd uaddl uaddll ssub ssubl ssubll usub usubl usubll smul smull smulll umul umull umulll";

/// The family of `base` and what stands behind its name: `rotateleft`, `32`.
pub fn family(base: []const u8) ?struct { []const u8, []const u8 } {
    for (families) |f| {
        const rest = std.mem.cutPrefix(u8, base, f[0]) orelse continue;
        var words = std.mem.splitScalar(u8, f[1], ' ');
        while (words.next()) |w| if (std.mem.eql(u8, w, rest)) return .{ f[0], rest };
    }
    return null;
}
/// `saddll` of `saddll_overflow`.
pub fn overflow(base: []const u8) ?[]const u8 {
    const name = std.mem.cutSuffix(u8, base, "_overflow") orelse return null;
    return if (isIn(overflows, name)) name else null;
}

pub fn has(full: []const u8) bool {
    const base = std.mem.cutPrefix(u8, full, "__builtin_") orelse return false;
    return std.meta.stringToEnum(Own, base) != null or isIn(constants, base) or library(base) != null or family(base) != null or overflow(base) != null;
}
/// What only C has.
pub fn hasOfC(full: []const u8) bool {
    const base = std.mem.cutPrefix(u8, full, "__builtin_") orelse return false;
    return isIn("types_compatible_p choose_expr bitoffsetof LINE FILE FUNCTION", base);
}

fn isIn(words: []const u8, name: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, words, ' ');
    while (it.next()) |w| if (std.mem.eql(u8, w, name)) return true;
    return false;
}

test "names of GNU C" {
    const yes = std.testing.expect;
    try yes(has("__builtin_printf") and has("__builtin___memcpy_chk") and has("__builtin___clear_cache") and has("__builtin_umulll_overflow"));
    try yes(has("__builtin_clrsb") and has("__builtin_addcll") and has("__builtin_rotateleft16") and has("__builtin_object_size"));
    try yes(!has("__builtin_rotateleft") and !has("__builtin_addcq") and !has("printf") and !has("__builtin_ladd_overflow") and !has("__builtin_clear_cache"));
}
