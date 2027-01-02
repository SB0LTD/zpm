//! @zpm/cxx: what `__has_builtin`, `__has_feature` and `__has_attribute` answer, and the names of
//! the built-in type traits and functions. A name stands here only when the compiler has it:
//! the libraries take another way when the answer is no.

const std = @import("std");
const diagnostic = @import("diagnostic.sig");
const x86 = @import("opt").x86_lower;
const language = @import("language.sig");
const gnu_names = @import("gnu_names.sig");

pub const Options = struct {
    /// 17, 20, 23 or 26 (libc++ itself is built as 26).
    standard: u8 = 20,
    exceptions: bool = true,
    rtti: bool = true,
    char_unsigned: bool = false,
    /// Every access has to be aligned (`module.Options.strict_align`), on a processor that does not
    /// want that by itself.
    strict_align: bool = false,
    thread_sanitizer: bool = false,
    /// -fno-access-control takes it away: `private` and `protected` mean nothing then.
    access_control: bool = true,
    /// Somebody asks which parameters are said not to be null: they are remembered.
    nonnull: bool = false,
    /// -fwasm-exceptions: the engine passes them on.
    wasm_exceptions: bool = false,
    /// The -W flags.
    warnings: diagnostic.Set = .{},
    /// The target is Microsoft's (`Target.msvc`): what the preprocessor has to know.
    msvc: bool = false,
    /// -fms-extensions, which Microsoft's targets have anyway: `##` can make the beginning of a comment.
    ms_extensions: bool = false,
    /// Of Microsoft's ABI: the compiler's version the headers ask for (`_MSC_VER`), and whether the
    /// C library is a DLL.
    msc_version: u32 = 1944,
    msvc_dll: bool = false,
    /// The processor is an x86: `__has_builtin` knows its functions.
    x86: bool = false,
    /// -msve-vector-bits: how large the vectors of SVE are; 0: the machine says it.
    sve_bits: u16 = 0,
    /// C instead of C++; `standard` is then 11, 17 or 23.
    c: bool = false,
    /// With `standard` 11: `__STDC_VERSION__` is that of C99, or there is none, and functions that
    /// nobody declared and names without a type are int, as before C99.
    old: enum { no, c99, c90 } = .no,
    /// `inline` as GNU C had it before C99 (-fgnu89-inline, and with C90).
    gnu_inline: bool = false,
    /// -fdollars-in-identifiers
    dollars: bool = true,
    /// -fshort-enums: an enumeration is as small as its values allow.
    short_enums: bool = false,
    /// Objective-C, alone or with C++.
    objc: bool = false,
    /// `^{ }`
    blocks: bool = false,
    /// Objects are counted by the compiler (-fobjc-arc); `weak`: `__weak` without that.
    arc: bool = false,
    weak: bool = false,
    /// What was written is kept beside what it means, for a reader that translates the source:
    /// see kept.sig. Only for C, and nothing is made of its functions.
    keep: bool = false,
};

/// Type traits: written like calls whose arguments are types. The field's name is the spelling.
pub const Trait = enum(u8) {
    // Of one type, to bool.
    __is_abstract,
    __is_aggregate,
    __is_array,
    __is_bounded_array,
    __is_class,
    __is_compound,
    __is_const,
    __is_destructible,
    __is_empty,
    __is_enum,
    __is_final,
    __is_function,
    __is_fundamental,
    __is_integral,
    __is_lvalue_reference,
    __is_member_function_pointer,
    __is_member_object_pointer,
    __is_member_pointer,
    __is_nothrow_destructible,
    __is_object,
    __is_pod,
    __is_pointer,
    __is_polymorphic,
    __is_reference,
    __is_rvalue_reference,
    __is_scalar,
    __is_scoped_enum,
    __is_signed,
    __is_standard_layout,
    __is_trivial,
    __is_trivially_copyable,
    __is_trivially_destructible,
    __is_unbounded_array,
    __is_union,
    __is_unsigned,
    __is_void,
    __is_volatile,
    __is_literal_type,
    __has_trivial_destructor,
    __has_unique_object_representations,
    __has_virtual_destructor,
    // traits_more.sig
    __is_trivially_equality_comparable,
    __builtin_is_implicit_lifetime,
    // Of two types, to bool.
    __is_assignable,
    __is_base_of,
    __is_convertible,
    __is_convertible_to,
    __is_nothrow_assignable,
    __is_nothrow_convertible,
    __is_same,
    __is_trivially_assignable,
    __reference_constructs_from_temporary,
    __reference_converts_from_temporary,
    // traits_more.sig
    __builtin_is_virtual_base_of,
    __builtin_lt_synthesizes_from_spaceship,
    // Of a type and the arguments of its constructor, to bool.
    __is_constructible,
    __is_nothrow_constructible,
    __is_trivially_constructible,
    // To a number.
    __array_rank,
    __array_extent,
    // To a type.
    __add_lvalue_reference,
    __add_pointer,
    __add_rvalue_reference,
    __decay,
    __make_signed,
    __make_unsigned,
    __remove_all_extents,
    __remove_const,
    __remove_cv,
    __remove_cvref,
    __remove_extent,
    __remove_pointer,
    __remove_reference_t,
    __remove_volatile,
    __underlying_type,
    // To a type, with arguments in `<` and `>`.
    __make_integer_seq,
    __type_pack_element,

    pub fn givesType(t: Trait) bool {
        return @backingInt(t) >= @backingInt(Trait.__add_lvalue_reference);
    }
    /// Written like a template.
    pub fn takesAngles(t: Trait) bool {
        return t == .__make_integer_seq or t == .__type_pack_element;
    }
    /// How many arguments it takes; null: one or more.
    pub fn arity(t: Trait) ?u32 {
        return switch (t) {
            .__is_assignable,
            .__is_base_of,
            .__is_convertible,
            .__is_convertible_to,
            .__is_nothrow_assignable,
            .__is_nothrow_convertible,
            .__is_same,
            .__is_trivially_assignable,
            .__reference_constructs_from_temporary,
            .__reference_converts_from_temporary,
            .__builtin_is_virtual_base_of,
            .__builtin_lt_synthesizes_from_spaceship,
            .__array_extent,
            => 2,
            .__is_constructible, .__is_nothrow_constructible, .__is_trivially_constructible => null,
            else => 1,
        };
    }
};

/// Built-in functions that are no calls to the C library.
pub const Builtin = enum(u8) {
    __builtin_abort,
    __builtin_add_overflow,
    __builtin_addressof,
    __builtin_alloca,
    __builtin_assume,
    __builtin_assume_aligned,
    __builtin_assume_dereferenceable,
    __builtin_bswap16,
    __builtin_bswap32,
    __builtin_bswap64,
    __builtin_clz,
    __builtin_clzl,
    __builtin_clzll,
    __builtin_constant_p,
    __builtin_ctz,
    __builtin_ctzl,
    __builtin_ctzll,
    __builtin_expect,
    __builtin_extract_return_addr,
    __builtin_ffs,
    __builtin_ffsl,
    __builtin_ffsll,
    __builtin_frame_address,
    __builtin_huge_val,
    __builtin_huge_valf,
    __builtin_huge_vall,
    __builtin_is_constant_evaluated,
    __builtin_launder,
    __builtin_memchr,
    __builtin_memcmp,
    __builtin_memcpy,
    __builtin_memmove,
    __builtin_memset,
    __builtin_mul_overflow,
    __builtin_nan,
    __builtin_nanf,
    __builtin_nanl,
    __builtin_operator_delete,
    __builtin_operator_new,
    __builtin_parity,
    __builtin_parityl,
    __builtin_parityll,
    __builtin_popcount,
    __builtin_popcountl,
    __builtin_popcountll,
    __builtin_prefetch,
    __builtin_return_address,
    __builtin_strlen,
    __builtin_sub_overflow,
    __builtin_thread_pointer,
    __builtin_trap,
    __builtin_unreachable,
    __builtin_va_copy,
    __builtin_va_end,
    __builtin_va_start,
    __c11_atomic_compare_exchange_strong,
    __c11_atomic_compare_exchange_weak,
    __c11_atomic_exchange,
    __c11_atomic_fetch_add,
    __c11_atomic_fetch_and,
    __c11_atomic_fetch_max,
    __c11_atomic_fetch_min,
    __c11_atomic_fetch_nand,
    __c11_atomic_fetch_or,
    __c11_atomic_fetch_sub,
    __c11_atomic_fetch_xor,
    __c11_atomic_init,
    __c11_atomic_is_lock_free,
    __c11_atomic_load,
    __c11_atomic_signal_fence,
    __c11_atomic_store,
    __c11_atomic_thread_fence,
    // atomics.sig reads what they do from these names.
    __atomic_load,
    __atomic_load_n,
    __atomic_store,
    __atomic_store_n,
    __atomic_exchange,
    __atomic_exchange_n,
    __atomic_compare_exchange,
    __atomic_compare_exchange_n,
    __atomic_fetch_add,
    __atomic_fetch_sub,
    __atomic_fetch_and,
    __atomic_fetch_or,
    __atomic_fetch_xor,
    __atomic_fetch_nand,
    __atomic_fetch_max,
    __atomic_fetch_min,
    __atomic_add_fetch,
    __atomic_sub_fetch,
    __atomic_and_fetch,
    __atomic_or_fetch,
    __atomic_xor_fetch,
    __atomic_nand_fetch,
    __atomic_max_fetch,
    __atomic_min_fetch,
    __atomic_test_and_set,
    __atomic_clear,
    __atomic_thread_fence,
    __atomic_signal_fence,
    __atomic_always_lock_free,
    __atomic_is_lock_free,
    __sync_fetch_and_add,
    __sync_fetch_and_sub,
    __sync_fetch_and_and,
    __sync_fetch_and_or,
    __sync_fetch_and_xor,
    __sync_fetch_and_nand,
    __sync_add_and_fetch,
    __sync_sub_and_fetch,
    __sync_and_and_fetch,
    __sync_or_and_fetch,
    __sync_xor_and_fetch,
    __sync_nand_and_fetch,
    __sync_bool_compare_and_swap,
    __sync_val_compare_and_swap,
    __sync_lock_test_and_set,
    __sync_lock_release,
    __sync_synchronize,
    __sync_swap,
    // vectors.sig
    __builtin_complex,
    __builtin_shufflevector,
    __builtin_reduce_add,
    __builtin_reduce_mul,
    __builtin_reduce_and,
    __builtin_reduce_or,
    __builtin_reduce_xor,
    __builtin_reduce_max,
    __builtin_reduce_min,
    // Coroutines: the address is that of the frame. The last two are only written by coroutine.sig.
    __builtin_coro_resume,
    __builtin_coro_destroy,
    __builtin_coro_done,
    __builtin_coro_promise,
    __builtin_coro_noop,
    __builtin_coro_frame,
    __builtin_coro_size,
    // x86_vectors.sig; the name stands in the tree of the callee.
    /// One of `__builtin_ia32_`.
    ia32_function,
    general_function,
    // builtins.sig
    /// One of `libraryFunction`.
    library_function,
    /// One of gnu_names.sig with code of its own; the name stands in the tree of the callee.
    gnu_function,
    __builtin_bswap128,
    __builtin_bswapg,
    __builtin_clzg,
    __builtin_ctzg,
    __builtin_popcountg,
    __builtin_eh_return_data_regno,
    __builtin_fpclassify,
    __builtin_isfinite,
    __builtin_isgreater,
    __builtin_isgreaterequal,
    __builtin_isinf,
    __builtin_isless,
    __builtin_islessequal,
    __builtin_islessgreater,
    __builtin_isnan,
    __builtin_isnormal,
    __builtin_isunordered,
    __builtin_nans,
    __builtin_nansf,
    __builtin_nansl,
    __builtin_signbit,
    __builtin_verbose_trap,
    /// padding.sig, lifetime.sig
    __builtin_clear_padding,
    __builtin_is_within_lifetime,
    // WebAssembly
    __builtin_wasm_memory_size,
    __builtin_wasm_memory_grow,
    __builtin_wasm_throw,
};

/// A function of the C library that has a second name with `__builtin_` in front. The signature is
/// a letter for the result and one for each parameter: R `real`, D long double, i int, l long,
/// L long long, z size_t, W wchar_t; the pointers s to const char, c to char, p to const void,
/// w to const wchar_t, u to wchar_t, I to int, P to R.
pub const LibraryFunction = struct {
    name: []const u8,
    signature: []const u8,
    real: Real = .double,

    pub const Real = enum {
        double,
        float,
        ldouble,
        /// `_Float16`, done with the function for float, and `__float128`.
        half,
        quad,
    };
};

/// Those with a variant for each floating point type.
const real_functions = [_]struct { []const u8, []const u8 }{
    .{ "RR", "acos acosh asin asinh atan atanh cbrt ceil cos cosh erf erfc exp exp2 expm1 fabs floor lgamma log log10 log1p log2 logb nearbyint rint round roundeven sin sinh sqrt tan tanh tgamma trunc" },
    .{ "RRR", "atan2 copysign fdim fmax fmin fmod hypot nextafter pow remainder" },
    .{ "RRRR", "fma" },
    .{ "iR", "ilogb" },
    .{ "lR", "lrint lround" },
    .{ "LR", "llrint llround" },
    .{ "RRi", "ldexp scalbn" },
    .{ "RRl", "scalbln" },
    .{ "RRI", "frexp" },
    .{ "RRP", "modf" },
    .{ "RRRI", "remquo" },
    .{ "RRD", "nexttoward" },
};
const other_functions = [_]struct { []const u8, []const u8, []const u8 }{
    .{ "abs", "ii", "abs" },
    .{ "labs", "ll", "labs" },
    .{ "llabs", "LL", "llabs" },
    .{ "char_memchr", "csiz", "memchr" },
    .{ "strcat", "ccs", "strcat" },
    .{ "strchr", "csi", "strchr" },
    .{ "strcmp", "iss", "strcmp" },
    .{ "strcpy", "ccs", "strcpy" },
    .{ "strncmp", "issz", "strncmp" },
    .{ "strncpy", "ccsz", "strncpy" },
    .{ "strpbrk", "css", "strpbrk" },
    .{ "strrchr", "csi", "strrchr" },
    .{ "strstr", "css", "strstr" },
    .{ "wcscmp", "iww", "wcscmp" },
    .{ "wcslen", "zw", "wcslen" },
    .{ "wmemchr", "uwWz", "wmemchr" },
    .{ "wmemcmp", "iwwz", "wmemcmp" },
};

pub fn libraryFunction(full: []const u8) ?LibraryFunction {
    const name = std.mem.cutPrefix(u8, full, "__builtin_") orelse return null;
    if (name.len == 0) return null;
    for (other_functions) |f| if (std.mem.eql(u8, f[0], name)) return .{ .name = f[2], .signature = f[1] };
    // `modf` is no variant of `mod`, and `modff` one of it: the whole name first.
    for (0..2) |short| {
        const stem = name[0 .. name.len - short];
        const last = name[name.len - 1];
        if (short == 1 and last != 'f' and last != 'l') break;
        for (real_functions) |f| {
            var words = std.mem.tokenizeScalar(u8, f[1], ' ');
            while (words.next()) |w| if (std.mem.eql(u8, w, stem)) {
                return .{ .name = name, .signature = f[0], .real = if (short == 0) .double else if (last == 'f') .float else .ldouble };
            };
        }
    }
    const ends: struct { []const u8, LibraryFunction.Real, usize } = if (std.mem.endsWith(u8, name, "f16")) .{ "f16", .half, 1 } else if (std.mem.endsWith(u8, name, "f128")) .{ "f128", .quad, 4 } else return null;
    const stem = name[0 .. name.len - ends[0].len];
    for (real_functions) |f| {
        if (ends[1] == .half and std.mem.indexOfAny(u8, f[0], "PD") != null) continue;
        var words = std.mem.tokenizeScalar(u8, f[1], ' ');
        while (words.next()) |w| if (std.mem.eql(u8, w, stem)) return .{ .name = name[0 .. stem.len + ends[2]], .signature = f[0], .real = ends[1] };
    }
    return null;
}

/// A function that elements.sig knows: for numbers, or for vectors element by element.
pub const Elementwise = struct {
    /// Behind `__builtin_elementwise_`.
    name: []const u8,
    args: usize,
    /// It adds the elements of its first argument to the second.
    sums: bool = false,
};
const elementwise_names = [_][]const u8{
    "abs popcount ceil floor trunc round roundeven rint nearbyint sqrt sin cos tan asin acos atan sinh cosh tanh exp exp2 log log2 log10",
    "max min pow atan2 fmod copysign maxnum minnum add_sat sub_sat clzg ctzg",
    "fma fshl fshr",
};

/// Where `name` stands in the lists: how many arguments it has.
fn argumentsIn(lists: []const []const u8, name: []const u8) ?usize {
    for (lists, 1..) |list, n| {
        var words = std.mem.tokenizeScalar(u8, list, ' ');
        while (words.next()) |w| if (std.mem.eql(u8, w, name)) return n;
    }
    return null;
}

pub fn elementwise(full: []const u8) ?Elementwise {
    if (std.mem.eql(u8, full, "__builtin_ordered_reduce_fadd") or std.mem.eql(u8, full, "__builtin_reduce_assoc_fadd")) return .{ .name = full, .args = 2, .sums = true };
    const name = std.mem.cutPrefix(u8, full, "__builtin_elementwise_") orelse return null;
    return .{ .name = name, .args = argumentsIn(&elementwise_names, name) orelse return null };
}

/// How many arguments the function `text`, `elementwise_` and what it does, has: x86_vectors.sig does
/// it with whole vectors.
pub fn elementwiseArguments(text: []const u8) ?usize {
    const name = std.mem.cutPrefix(u8, text, "elementwise_") orelse return null;
    return argumentsIn(&elementwise_names, name);
}

/// `target("...")` is carried out on an x86 only.
pub fn hasTarget(o: *const Options, name: []const u8) bool {
    return o.x86 and std.mem.eql(u8, plain(name), "target");
}

/// Functions of x86_vectors.sig, for `__has_builtin`.
pub fn hasVectorBuiltin(o: *const Options, full: []const u8) bool {
    const name = std.mem.cutPrefix(u8, full, "__builtin_") orelse return false;
    if (isIn(name, &.{ "nondeterministic_value", "nontemporal_load", "nontemporal_store" })) return true;
    if (!o.x86) return false;
    if (isIn(name, &.{ "readcyclecounter", "cpu_init", "cpu_supports", "cpu_is" }) or elementwiseArguments(name) != null) return true;
    const b = x86.find(std.mem.cutPrefix(u8, name, "ia32_") orelse return false) orelse return false;
    return b.how.len != 0;
}

/// Keywords that `__has_builtin` knows as well.
const keyword_builtins = [_][]const u8{ "__builtin_bit_cast", "__builtin_convertvector", "__builtin_offsetof", "__builtin_va_arg" };

pub fn hasBuiltin(name: []const u8) bool {
    for (std.enums.values(Trait)) |t| if (std.mem.eql(u8, @tagName(t), name)) return true;
    for (std.enums.values(Builtin)) |t| if (std.mem.eql(u8, @tagName(t), name)) return true;
    for (keyword_builtins) |k| if (std.mem.eql(u8, k, name)) return true;
    return libraryFunction(name) != null or elementwise(name) != null or gnu_names.has(name) or @import("site.sig").isKnown(name);
}

fn isIn(name: []const u8, list: []const []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

/// `__name__` is `name`.
fn plain(name: []const u8) []const u8 {
    if (name.len > 4 and std.mem.startsWith(u8, name, "__") and std.mem.endsWith(u8, name, "__")) return name[2 .. name.len - 2];
    return name;
}

pub fn hasFeature(o: *const Options, name: []const u8) bool {
    const f = plain(name);
    if (language.hasFeature(o, f)) |yes| return yes;
    if (isIn(f, &.{ "cxx_exceptions", "cxx_attributes" })) return o.exceptions or f[4] == 'a';
    if (std.mem.eql(u8, f, "cxx_rtti")) return o.rtti;
    if (std.mem.eql(u8, f, "thread_sanitizer")) return o.thread_sanitizer;
    return isIn(f, &.{
        "cxx_alias_templates",
        "cxx_alignas",
        "cxx_auto_type",
        "cxx_constexpr",
        "cxx_decltype",
        "cxx_defaulted_functions",
        "cxx_deleted_functions",
        "cxx_explicit_conversions",
        "cxx_generalized_initializers",
        "cxx_inline_namespaces",
        "cxx_lambdas",
        "cxx_noexcept",
        "cxx_nullptr",
        "cxx_range_for",
        "cxx_raw_string_literals",
        "cxx_reference_qualified_functions",
        "cxx_rvalue_references",
        "cxx_static_assert",
        "cxx_strong_enums",
        "cxx_thread_local",
        "cxx_unicode_literals",
        "cxx_user_literals",
        "cxx_variadic_templates",
        "cxx_variable_templates",
        "cxx_atomic",
        "c_atomic",
        "tls",
    });
}

pub fn hasExtension(o: *const Options, name: []const u8) bool {
    return hasFeature(o, name) or isIn(plain(name), &.{ "gnu_asm", "statement_expressions" });
}

/// Attributes whose meaning is carried out, or which may be ignored without changing the program.
/// The value is what `__has_cpp_attribute` gives. `scope` is "", "gnu" or "clang" (also `_Clang`),
/// or with Microsoft's ABI "msvc", where the standard's `no_unique_address` is not carried out.
pub fn hasAttributeFor(o: *const Options, scope: []const u8, name: []const u8) u32 {
    if (o.msvc) {
        if (isIn(scope, &.{"msvc"})) return @intFromBool(isIn(name, &.{ "no_unique_address", "forceinline", "noinline", "intrinsic", "constexpr" }));
        if (plain(scope).len == 0 and isIn(name, &.{"no_unique_address"})) return 0;
    }
    return hasAttribute(scope, name);
}
/// `__has_c_attribute`: the standard's have the numbers of C23.
pub fn hasCAttribute(o: *const Options, scope: []const u8, name: []const u8) u32 {
    if (plain(scope).len != 0) return hasAttributeFor(o, scope, name);
    return if (isIn(plain(name), &.{ "deprecated", "fallthrough", "maybe_unused", "nodiscard", "noreturn", "_Noreturn" })) 202311 else 0;
}
/// `__has_declspec_attribute`.
pub fn hasDeclspec(name: []const u8) bool {
    return isIn(name, &.{ "align", "allocate", "allocator", "code_seg", "deprecated", "dllexport", "dllimport", "empty_bases", "noalias", "noinline", "noreturn", "nothrow", "novtable", "restrict", "safebuffers", "selectany", "thread", "uuid" });
}
pub fn hasAttribute(scope: []const u8, name: []const u8) u32 {
    const n = plain(name);
    const s = plain(scope);
    if (s.len == 0) {
        const standard = [_]struct { []const u8, u32 }{
            .{ "noreturn", 200809 },
            .{ "carries_dependency", 200809 },
            .{ "deprecated", 201309 },
            .{ "fallthrough", 201603 },
            .{ "nodiscard", 201907 },
            .{ "maybe_unused", 201603 },
            .{ "likely", 201803 },
            .{ "unlikely", 201803 },
            .{ "no_unique_address", 201803 },
        };
        for (standard) |a| if (std.mem.eql(u8, a[0], n)) return a[1];
        return 0;
    }
    const gnu = isIn(s, &.{"gnu"});
    if (!gnu and !isIn(s, &.{ "clang", "_Clang" })) return 0;
    const both = isIn(n, &.{
        "abi_tag",
        "alias",
        "aligned",
        "alloc_size",
        "always_inline",
        "artificial",
        "assume_aligned",
        "cleanup",
        "flatten",
        "gnu_inline",
        "leaf",
        "mode",
        "naked",
        "no_stack_protector",
        "sentinel",
        "transparent_union",
        "cold",
        "const",
        "constructor",
        "deprecated",
        "destructor",
        "dllexport",
        "dllimport",
        "export_name",
        "fallthrough",
        "format",
        "init_priority",
        "hot",
        "import_module",
        "import_name",
        "malloc",
        "may_alias",
        "min_vector_width",
        "no_sanitize",
        "no_sanitize_coverage",
        "no_sanitize_thread",
        "no_sanitize_undefined",
        "noinline",
        "nonnull",
        "noreturn",
        "nothrow",
        "packed",
        "pure",
        "returns_nonnull",
        "returns_twice",
        "section",
        "tls_model",
        "unused",
        "used",
        "vector_size",
        "visibility",
        "warn_unused_result",
        "weak",
    });
    const clang = isIn(n, &.{
        "acquire_capability",
        "acquire_shared_capability",
        "arm_sve_vector_bits",
        "capability",
        "exclude_from_explicit_instantiation",
        "ext_vector_type",
        "neon_polyvector_type",
        "neon_vector_type",
        "internal_linkage",
        "lifetimebound",
        "no_specializations",
        "no_thread_safety_analysis",
        "noescape",
        "nodebug",
        "preferred_name",
        "release_capability",
        "release_shared_capability",
        "requires_capability",
        "scoped_lockable",
        "trivial_abi",
        "try_acquire_capability",
        "try_acquire_shared_capability",
        "type_visibility",
        "uninitialized",
        "using_if_exists",
    });
    return @intFromBool(both or clang);
}

test "answers" {
    const o: Options = .{ .exceptions = false };
    try std.testing.expect(hasBuiltin("__is_same") and hasBuiltin("__builtin_unreachable"));
    try std.testing.expect(!hasBuiltin("__builtin_nothing") and hasBuiltin("__builtin_sqrtl"));
    try std.testing.expectEqualStrings("modff", libraryFunction("__builtin_modff").?.name);
    try std.testing.expectEqualStrings("RRP", libraryFunction("__builtin_modff").?.signature);
    try std.testing.expect(libraryFunction("__builtin_modf").?.real == .double and libraryFunction("__builtin_erff").?.real == .float);
    try std.testing.expect(std.mem.eql(u8, libraryFunction("__builtin_sqrtf16").?.name, "sqrtf") and std.mem.eql(u8, libraryFunction("__builtin_fabsf128").?.name, "fabsf128"));
    try std.testing.expect(libraryFunction("__builtin_modff16") == null and libraryFunction("__builtin_f16") == null and libraryFunction("__builtin_f") == null and libraryFunction("sqrt") == null);
    try std.testing.expect(!hasFeature(&o, "cxx_exceptions") and hasFeature(&o, "__cxx_attributes__") and hasFeature(&o, "cxx_lambdas"));
    try std.testing.expectEqual(@as(u32, 201907), hasAttribute("", "nodiscard"));
    try std.testing.expectEqual(@as(u32, 1), hasAttribute("_Clang", "__lifetimebound__"));
    try std.testing.expectEqual(@as(u32, 0), hasAttribute("msvc", "no_unique_address"));
}
