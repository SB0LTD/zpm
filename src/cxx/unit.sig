//! @zpm/cxx: one translation unit: its declarations, scopes, classes, templates and the trees of
//! its expressions and statements. Every part of the front end works on a `*Unit`; everything in
//! it is an index into one of these lists.

const std = @import("std");
const base = @import("base.sig");
const lex = @import("lex.sig");
const pp = @import("pp.sig");
const types = @import("types.sig");
const features = @import("features.sig");
const diagnostic = @import("diagnostic.sig");
const attr_more = @import("attr_more.sig");
const Target = @import("target.sig").Target;
const constant = @import("constant.sig");
const records_ = @import("records.sig");
const objc_ = @import("objc.sig");
const kept_ = @import("kept.sig");
const modules = @import("modules.sig");

const none = base.none;
const Error = base.Error;
const Sym = base.Sym;
const List = base.List;
const Type = types.Type;

pub const DeclKind = enum(u8) {
    /// Of a scope that is no declaration's.
    nothing,
    namespace,
    /// `a`: the namespace meant.
    namespace_alias,
    /// `using namespace`: `a` is it. Has no name.
    using_directive,
    /// A using-declaration: `a` is the declaration it brings in.
    using_shadow,
    /// `using T::name;` in a template: `ty` is member_of.
    using_dependent,
    variable,
    parameter,
    /// Non-static data member; `x` is its Field.
    field,
    /// `x` is its Func.
    function,
    /// typedef or alias.
    alias,
    /// `x` is its Class.
    class,
    /// `ty` is the enumeration, `a` raw underlying type.
    enumeration,
    /// `a` and `b`: the low and high 32 bits of the value.
    enumerator,
    /// `x` is its Template. The declaration it makes is `Template.pattern`.
    template,
    /// `ty` is param, or the type of the constant; `x` is a TemplateParam.
    template_param,
    label,
    /// `auto [a, b]`: `a` is the hidden variable, `b` the index.
    binding,
};

pub const Access = enum(u2) { public, protected, private };

pub const DeclFlags = packed struct(u32) {
    static: bool = false,
    @"extern": bool = false,
    @"inline": bool = false,
    constexpr: bool = false,
    consteval: bool = false,
    constinit: bool = false,
    thread_local: bool = false,
    mutable: bool = false,
    friend: bool = false,
    /// Has a body or an initializer that defines it.
    defined: bool = false,
    /// `extern "C"`.
    c_linkage: bool = false,
    /// Local to the translation unit whatever its storage class: in an unnamed namespace.
    internal: bool = false,
    access: Access = .public,
    /// Unnamed, and its members are found in the scope around it.
    anonymous: bool = false,
    /// Found only through argument-dependent lookup: a friend declared nowhere else.
    hidden: bool = false,
    @"noreturn": bool = false,
    weak: bool = false,
    used: bool = false,
    deprecated: bool = false,
    always_inline: bool = false,
    no_inline: bool = false,
    /// Something needs its code.
    wanted: bool = false,
    invalid: bool = false,
    /// typedef names a class or enumeration that has no name of its own.
    names_unnamed: bool = false,
    pack: bool = false,
    visibility: Visibility = .none,
    /// `Unit.linkages` has more to say about it.
    linkage: bool = false,
    /// A static member with its value in the class that is defined outside of it too.
    outside: bool = false,
    /// `template void f<int>();`: made in this file, used here or not.
    made_here: bool = false,
    /// `template <> void A<int>::f() {}`: written for these arguments, though its class was not.
    specialized: bool = false,
};

pub const Visibility = enum(u2) {
    /// As what it is a member of, or the options, say.
    none,
    default,
    hidden,
    protected,
};

/// `#pragma weak name = to`
pub const WeakAlias = struct { name: Sym, to: Sym, loc: u32 };

/// Attributes for the linker, which few declarations have.
pub const Linkage = struct {
    decl: u32 = none,
    /// Another name of this one.
    alias: Sym = none,
    section: Sym = none,
    /// Run before `main`, or after it, in this order.
    constructor: ?u16 = null,
    destructor: ?u16 = null,
    init_priority: u16 = 65535,
    dllexport: bool = false,
    /// Never gets a stack protector.
    unprotected: bool = false,
    dllimport: bool = false,
    /// `__declspec(uuid("..."))`, without quotes and braces.
    uuid: Sym = none,
    /// WebAssembly: names outside of the module.
    import_module: Sym = none,
    import_name: Sym = none,
    export_name: Sym = none,
    /// How a variable of a thread is found, whatever the options say.
    tls_model: ?@import("cpu.sig").Model = null,
    /// Like setjmp.
    returns_twice: bool = false,
    /// It reads or sets the floating-point environment: its code is as it was written.
    exact_math: bool = false,
    /// no_sanitize: a set of the optimizer's ubsan.sig, and the others.
    no_ubsan: u32 = 0,
    no_tsan: bool = false,
    no_coverage: bool = false,
    /// Parameters that are not null, the first as bit 0; the object of a member function counts.
    /// Only with `features.Options.nonnull`.
    nonnull: u32 = 0,
    returns_nonnull: bool = false,
    nonnull_loc: u32 = 0,
    /// `cleanup(f)` of a variable in a function: the function, and the statement that calls it with
    /// the variable's address when its block ends.
    cleanup: u32 = none,
    at_end: u32 = none,
    /// `alias` is a function that says at the start of the program which function this one is.
    ifunc: bool = false,
    /// registers.sig: a variable in the register that its `asm_name` says, in the whole file; a
    /// function that is only its `asm`.
    in_register: bool = false,
    naked: bool = false,
    /// `force_align_arg_pointer`: the caller, on 32-bit x86, may have aligned the stack to 4 bytes only.
    force_align: bool = false,
    /// attr_more.sig: an interrupt calls it; its names with versions; a variable that other files may
    /// begin too, or not, whatever the options say; it may be missing where the program runs; only
    /// this file knows it.
    interrupt: attr_more.Interrupt = .no,
    interrupt_kind: u8 = 0,
    versions: attr_more.Versions = .{},
    common: ?bool = null,
    weak_import: bool = false,
    internal: bool = false,
    /// A variable with the values for the array without a length at the end of this one.
    tail: u32 = none,
};

pub const Decl = struct {
    kind: DeclKind,
    name: Sym = none,
    loc: u32 = 0,
    /// The scope it is a member of.
    scope: u32 = none,
    /// The scope it opens: namespaces, classes, functions, enumerations, templates (their parameters).
    inner: u32 = none,
    ty: Type = types.no_type,
    flags: DeclFlags = .{},
    /// Next with the same name in the same scope; next member of the scope.
    next: u32 = none,
    sibling: u32 = none,
    /// Of a lambda's field `a` is what it captures (lambda.sig).
    a: u32 = none,
    b: u32 = none,
    /// Index in the list of its kind; of a constexpr variable that is a class or an array: in
    /// `Unit.objects`, once its value was needed.
    x: u32 = none,
    /// Initializer: tokens (until it is read) or an expression.
    init: u32 = none,
    init_tokens: Range = .{},
    /// alignas, or 0; `asm("name")`, section and ABI tag of the attributes.
    alignment: u32 = 0,
    asm_name: Sym = none,
    abi_tag: Sym = none,
    /// Instantiated or specialized from this template (or this member of a class template), with `args`.
    from: u32 = none,
    args: types.Args = none,
};

/// A range of tokens, read when it is needed: bodies, default arguments, templates.
pub const Range = struct {
    start: u32 = 0,
    end: u32 = 0,

    pub fn empty(r: Range) bool {
        return r.start == r.end;
    }
};

/// What a function's name is.
pub const Role = enum(u8) { plain, constructor, destructor, conversion, operator, literal, guide };

pub const Func = struct {
    role: Role = .plain,
    /// Of `operator`: the operator; `()`, `[]` are l_paren and l_square, new and delete the
    /// keywords. For `new[]` and `delete[]` also `array`.
    op: lex.Kind = .eof,
    array: bool = false,
    virtual: bool = false,
    pure: bool = false,
    override: bool = false,
    final: bool = false,
    explicit: bool = false,
    deleted: bool = false,
    defaulted: bool = false,
    /// Declared by the compiler.
    implicit: bool = false,
    trivial: bool = false,
    /// exclude_from_explicit_instantiation.
    excluded: bool = false,
    /// The text of `target("...")`: what of the processor it may use.
    target: Sym = none,
    /// The function has no body in the program but is written by the compiler.
    synthesized: bool = false,
    /// `this` as an explicit first parameter.
    explicit_this: bool = false,
    /// Its body is being read.
    reading: bool = false,
    /// Declared inline only outside of its class.
    inline_later: bool = false,
    /// It has a `return` within an expression, `({ return x; })`.
    returns_inside: bool = false,
    /// The body's result is not known yet: `auto`.
    deduce_result: bool = false,
    /// The variable that has what an `__asm` of Visual C++ left as the result (ms_asm.sig), or none.
    asm_result: u32 = none,
    /// `auto` or `decltype_auto` when that was written for the result: a part of the names of Visual C++.
    auto_result: types.Kind = .void,
    /// Parameters: declarations, `nparams` from `params` in `extra`.
    params: u32 = 0,
    nparams: u32 = 0,
    body_tokens: Range = .{},
    /// Of a constructor, before the body.
    init_tokens: Range = .{},
    noexcept_tokens: Range = .{},
    requires_tokens: Range = .{},
    /// Of `enable_if`: a list with three numbers for each, the tree, and where its tokens begin and end.
    conditions: u32 = none,
    /// arg_pack.sig: the body, when it names the arguments behind its parameters; of a function made
    /// for such a call the number of the parameters with names. `packed_as`: the next one made from it.
    pack_tokens: Range = .{},
    pack_from: u32 = none,
    packed_as: u32 = none,
    /// `extern inline` as GNU C means it: this body is only for copies, and the function itself may follow.
    borrowed: bool = false,
    /// The tree, once read.
    body: u32 = none,
    /// Member initializers: list in `extra`.
    inits: u32 = none,
    /// Index in the vtable of the class, or none.
    slot: u32 = none,
    /// Visual C++: the vtable of this virtual base, or none, and of the part at this offset.
    slot_through: u32 = none,
    slot_offset: u32 = 0,
    /// Of an explicit specialization: declarations up to here are seen by its body, not only those in
    /// front of the class template. Of a function of a system's header: none behind it. Otherwise none.
    sees: u32 = none,
    /// Of a coroutine: its record in `Unit.coroutines`.
    co: u32 = none,
    /// Index in `Unit.says`, or none.
    says: u32 = none,
    /// Of a method of Objective-C: `Unit.objc.methods`.
    method: u32 = none,
    /// The object it gives has been retained for the caller: ns_returns_retained.
    returns_retained: bool = false,
};

/// What a coroutine does besides its body (coroutine.sig). All but the lists are settled trees.
pub const Coroutine = struct {
    function: u32,
    /// The word that makes it one.
    loc: u32,
    /// The hidden variable that is the promise.
    promise: u32 = none,
    /// For every parameter what makes the copy that the coroutine keeps; none for a reference.
    params: u32 = none,
    /// The calls that give the memory and take it back.
    allocate: u32 = none,
    free: u32 = none,
    /// The result when there is no memory: `allocate` then can give null.
    failure: u32 = none,
    /// The result of the call; or the variable `object`, from which `returned` makes it at the end.
    result: u32 = none,
    object: u32 = none,
    returned: u32 = none,
};

pub const Base = struct {
    /// The class; dependent bases keep their type.
    class: u32,
    ty: Type,
    access: Access = .public,
    virtual: bool = false,
    /// Of a base that is not virtual.
    offset: u64 = 0,
    /// Where it stands in the list of bases, and whether its access is not written there.
    loc: u32 = 0,
    implicit: bool = false,
};

/// Somebody a class calls its friend: a function, a class or a template; the next one.
pub const Friend = struct { decl: u32, next: u32 };

pub const Field = struct {
    /// The alignment of the typedef that is its type: it counts and not that of the type behind. Or 0.
    type_align: u32 = 0,
    /// Bytes from the start of the class; for a bit-field, of the unit that `bit` counts from.
    offset: u64 = 0,
    is_bits: bool = false,
    /// Width, and first bit counted from `offset`.
    bits: u32 = 0,
    bit: u32 = 0,
    /// Reads its size only when the program does not say it can overlap.
    no_unique_address: bool = false,
    /// Of its Class.
    index: u32 = 0,
};

/// #pragma vtordisp: which virtual bases get one, and what was pushed, two bits each.
pub const Vtordisp = struct {
    now: Mode = .needed,
    pushed: u64 = 0,
    depth: u8 = 0,
    pub const Mode = enum(u2) { never, needed, always };
};
pub const ClassKey = enum(u8) { class, @"struct", @"union" };

pub const Class = struct {
    decl: u32,
    key: ClassKey,
    complete: bool = false,
    being_defined: bool = false,
    /// Laid out: the numbers below mean something.
    laid_out: bool = false,
    final: bool = false,
    is_packed: bool = false,
    /// A union that a parameter of C may be, given one of its members.
    transparent: bool = false,
    lambda: bool = false,
    local: bool = false,
    /// `__declspec(novtable)`, `__declspec(empty_bases)`.
    novtable: bool = false,
    empty_bases: bool = false,
    // Counted while the members are read.
    polymorphic: bool = false,
    abstract: bool = false,
    has_user_constructor: bool = false,
    has_default_init: bool = false,
    /// The newest of `Unit.friends`; whether there are some that are not known: then everybody is one.
    friends: u32 = none,
    open_friends: bool = false,
    /// Declarations when the first `private:` and its like was read: members before it did not say it.
    says: u32 = none,
    /// Has `operator<=> = default`.
    ordered: bool = false,
    aggregate: bool = false,
    standard_layout: bool = false,
    pod: bool = false,
    empty: bool = false,
    trivial_copy: bool = false,
    trivial_destructor: bool = false,
    /// `Base`s in `Unit.bases`; `Decl`s of fields in `extra`.
    bases: u32 = 0,
    nbases: u32 = 0,
    fields: u32 = 0,
    nfields: u32 = 0,
    /// #pragma pack or 0; the class's own alignas.
    pack: u32 = 0,
    vtordisp: Vtordisp = .{},
    alignment: u32 = 0,
    // layout.sig
    size: u64 = 0,
    full_align: u32 = 1,
    /// Without the padding at the end, and without the virtual bases.
    data_size: u64 = 0,
    /// Size of the largest empty class inside it that could meet another of its type; 0: none.
    empty_limit: u64 = 0,
    nv_size: u64 = 0,
    nv_align: u32 = 1,
    /// Has a pointer to a vtable at offset 0 that it does not share with a base.
    own_vptr: bool = false,
    /// The class of the base whose vtable pointer it shares, or none; whether that is a virtual base.
    primary: u32 = none,
    primary_virtual: bool = false,
    /// Where its virtual bases are: triples (class, offset low, high) in `extra`, in the order of layout.
    vbases: u32 = 0,
    nvbases: u32 = 0,
    // Of Visual C++, ms_layout.sig: the alignment that was asked for, and the other one; where the
    // pointer to the table of virtual bases is, or none, and whether a base has it already; whether an
    // empty object is at the end or the start; which virtual bases have a vtordisp, by a bit.
    required_align: u32 = 0,
    ms_align: u32 = 1,
    vbptr: u32 = none,
    own_vbptr: bool = false,
    ends_empty: bool = false,
    leads_empty: bool = false,
    vtordisps: u64 = 0,
    /// A pointer to a member was needed before the class was known.
    unspecified: bool = false,
    /// Of a lambda: the number in its scope, its call operator, captures.
    number: u32 = 0,
    call: u32 = none,
    default_capture: enum(u8) { none, copy, ref } = .none,
    /// Where it stands: its tokens, scope and element of a pack; what was around its text.
    at: u32 = none,
    end: u32 = none,
    at_scope: u32 = none,
    at_index: u32 = none,
    outer_lambda: u32 = none,
    outer_function: u32 = none,
    outer_class: u32 = none,
    outer_this: Type = types.no_type,
    /// Of an instance: the template (or partial specialization) its text is from, the scope with
    /// its arguments, and the last definition of a member that has been read for it.
    pattern: u32 = none,
    last_member: u32 = none,
    /// Of a class declared in an instance: its text from `class` to `}`, until somebody needs it.
    later: Range = .{},
    /// blocks.sig: a block's own class; the type of the function that such a block, or what stands for
    /// all blocks of a type, calls.
    block: bool = false,
    block_of: Type = types.no_type,
    /// Of Objective-C: its place in `Unit.objc.interfaces`.
    objc: u32 = none,
};

pub const TemplateParam = struct {
    kind: enum(u8) { type, value, template },
    /// Of `value`: the tokens of its declaration; the type is read again when arguments are known.
    declaration: Range = .{},
    /// The declaration that gives its name.
    decl: u32 = none,
    pack: bool = false,
    depth: u32,
    index: u32,
    default: Range = .{},
    /// First parameter of the header the default stands in: its names are those of that header.
    default_header: u32 = none,
    /// The concept in front of it: tokens of the constraint.
    constraint: Range = .{},
    /// The same as it is written (written.sig): the concept and its arguments.
    concept: u32 = none,
    with: types.Args = none,
    /// Of `template <...> class C`: the header in it, its `requires` and the tree of that.
    inner: u32 = none,
    ninner: u32 = 0,
    inner_requires: Range = .{},
    inner_says: u32 = none,
};

/// The constraints of a function or function template as they are written, for its name (written.sig).
pub const Says = struct {
    /// Trees: `requires` behind the header and behind the parameters, or none.
    header: u32 = none,
    function: u32 = none,
    /// `C<int> auto f()`: the concept of the result and its arguments.
    result: u32 = none,
    result_args: types.Args = none,
    /// Headers around it without parameters, `template <>`: no depth of a parameter counts them.
    empty: u32 = 0,
    /// It names parameters of a class template around it.
    around: bool = false,
    /// There is something in it that cannot be written: its name has a hash of the tokens then.
    failed: bool = false,
};

/// What a requirement in a requires-expression is; none of these: an expression that has to be valid.
pub const Requirement = packed struct(u8) {
    type: bool = false,
    nested: bool = false,
    no_throw: bool = false,
    /// `-> C<int>`
    result: bool = false,
    _: u4 = 0,
};

pub const Template = struct {
    decl: u32,
    kind: enum(u8) { function, class, alias, variable, concept } = .function,
    concept: bool = false,
    /// Its tokens have the definition, not only a declaration.
    defined: bool = false,
    /// #pragma pack where it stands.
    packing: u32 = 0,
    vtordisp: Vtordisp = .{},
    /// The scope its tokens are read in, below that of the arguments: a friend's is the class around it.
    lexical: u32 = none,
    /// Of a class template: guides.sig has made those from its constructors.
    guide: bool = false,
    /// Of such a guide: the class template.
    guides: u32 = none,
    /// Of a class template whose guides are made: it has no constructors. Of a guide: it is that of
    /// an aggregate, with the types of the first members.
    aggregate: bool = false,
    /// Of a constructor that `using Base::Base;` brought: the template in the base.
    inherits: u32 = none,
    depth: u32 = 0,
    params: u32 = 0,
    nparams: u32 = 0,
    /// What stands after `template <...>`: read again with the arguments put in.
    tokens: Range = .{},
    /// Of an alias: attributes that change its type.
    attributes: Range = .{},
    requires: Range = .{},
    /// The declaration with its dependent types: for deduction and mangling.
    pattern: u32 = none,
    /// Index in `Unit.says`, or none.
    says: u32 = none,
    /// Default arguments that stand in another declaration than the one in `tokens`: its header, the
    /// names they were written with, and the scope around it.
    defaults: struct { params: u32 = none, lexical: u32 = none } = .{},
    /// Names declared later are not seen by the ordinary lookup of its instantiations.
    seen_until: u32 = 0,
    /// Of a partial specialization: the arguments it is for, and the template.
    args: types.Args = none,
    primary: u32 = none,
    /// The first partial specialization of this template, the next one.
    first_partial: u32 = none,
    next_partial: u32 = none,
    /// Of a class template: definitions of members outside of the class, in their order; the next one.
    /// Each is a Template that no declaration has: `decl` is the class template.
    first_member: u32 = none,
    last_member: u32 = none,
    next_member: u32 = none,
};

/// A made instance or an explicit specialization: (template, arguments) to its declaration.
/// `by`: the function or class whose text needed it first (trace.sig).
const Instance = struct { template: u32, args: types.Args, decl: u32, next: u32, loc: u32, state: State, by: u32 = none };
pub const State = enum(u8) { wanted, being_made, made, explicit };

pub const ScopeKind = enum(u8) { global, namespace, class, enumeration, function, block, template, params };

pub const Scope = struct {
    kind: ScopeKind,
    parent: u32,
    decl: u32,
    first: u32 = none,
    last: u32 = none,
    /// Using-directives and inline namespaces: chain of Links.
    links: u32 = none,
    is_inline: bool = false,
    /// Lambdas and local classes met, for their numbers.
    count: u32 = 0,
};
/// `by`: of a namespace's using-directive or unnamed namespace, the unit that has it (modules.sig), or none.
pub const Link = struct { scope: u32, next: u32, inline_child: bool, by: u32 = none };

pub const Category = enum(u8) { prvalue, xvalue, lvalue };

pub const Op = enum(u8) {
    nothing,
    // ---- expressions ----
    /// `a`, `b`: the value's low and high 64 bits, indexes in `wide`... kept in `value`.
    int,
    /// `a`: index in `reals`.
    real,
    /// Bytes `a`..`a + b` of `strings`, without the zero.
    string,
    null_ptr,
    this,
    /// `a`: the declaration; `b`: written template arguments or none; `c`: raw qualifier type or none.
    name,
    /// Overloaded functions or templates: `a`: list of declarations; `b`: arguments or none; `c`: name.
    overloads,
    /// `a`: raw qualifier type or none; `b`: name; `c`: arguments or none. Found at instantiation.
    /// `value`: 1 and the token it begins at; the same for the name of a template with arguments.
    dependent_name,
    /// `a`: object; `b`: declaration or list of them (then `flags.set`); `c`: written arguments or none.
    member,
    /// `a`: object; `b`: name; `c`: arguments or none.
    dependent_member,
    /// `x.~T()` of a scalar: `a` object.
    pseudo_destroy,
    /// `flags.sub` is the operator.
    unary,
    postfix,
    binary,
    assign,
    /// `a` ? `b` : `c`
    conditional,
    /// `a`: called; `b`: list of arguments.
    call,
    /// A call that uses the operator syntax; `a`: function, `b`: list.
    operator_call,
    index,
    /// `a`: operand, `ty`: the target; `sub`: CastKind.
    cast,
    /// `T(args)` or `T{args}`: `b`: list; `flags.braces`; `a`: constructor once chosen. Then
    /// `flags.alt`: the object is zeroed first. Without a constructor (an aggregate) `b` has a tree
    /// for every base and field, none for a field where nothing was given.
    construct,
    /// `b`: list. Of an array: its elements; `c`: what makes each of those not given, none: zero. `sub` 1:
    /// some have the same tree, which is evaluated once.
    braced,
    /// An array of numbers: the `b` bytes from `a` on of `strings`, as they are in memory, are its first
    /// elements; `c`: what each of the others is, none: zero. number_table.sig.
    bytes,
    /// Only in lists in braces: `a`: a list of numbers in `Preprocessor.tables`.
    table,
    /// `.name = value`: `a`: name, `b`: value.
    designated,
    /// `b`: list of arguments placed before the type; `a`: initializer; `ty`: pointer to the type; `c`: array size.
    /// `flags.braces`: an array whose size is that of the list. When it is settled `a` makes one
    /// object, or every element behind all dimensions; of an array type, it has the first values.
    new,
    delete,
    /// `a`: operand; the raw type when `b` is none.
    type_id,
    throw,
    sizeof_value,
    sizeof_type,
    alignof_type,
    sizeof_pack,
    noexcept_value,
    /// `a`: the class; `b`: list of the values of its fields.
    lambda,
    /// The same of a block, as the address of the object.
    block_literal,
    /// A `__block` variable `a`, whose record is at `b`, or in this function; that record.
    byref,
    byref_record,
    /// The address of the record `a` of `Unit.records`.
    record,
    /// Of Objective-C: `x.b` or `x[i]`, which is a message: `a` the object, `b` the property (none: `c`
    /// is the index), `value`: the class when `a` is none. It is gone when it is settled.
    property,
    /// `a` op ... op `b`; one of the two may be none; `sub`: operator.
    fold,
    expansion,
    /// Only in constraints that are written into names (written.sig) with `a`: list of parameters, `flags.alt`: it
    /// has brackets for them, and `b`: list of four words for each requirement.
    requires,
    /// `sub`: features.Trait; `b`: args.
    trait,
    offset_of,
    /// `a`: statement.
    statement_expr,
    /// Not settled: `a`: operand, `sub`: whether `co_await` or `co_yield`. Settled: `b`: list of the
    /// hidden variable of the awaiter and the calls that ask it whether it is ready, tell it that the
    /// coroutine has stopped, and give the value; `sub`, `c`: coroutine.sig's Suspends and Stage.
    co_await,
    /// `&&x`: `a`: the label. Its value is a number that only `goto *` of the same function understands.
    label_address,
    va_arg,
    /// Implicit: `a` is evaluated to a temporary object whose name this is.
    materialize,
    /// `(T){...}` of C: `a`: the hidden variable of the block around, made where this stands.
    compound_literal,
    /// A default argument: `a` is the parameter.
    default_arg,
    paren,

    // ---- statements ----
    empty,
    /// `b`: list.
    compound,
    expr_stmt,
    /// `b`: list of declarations.
    decl_stmt,
    /// `a`: condition, `b`: then, `c`: else (list index of (init, else) when `flags.init`).
    @"if",
    @"while",
    do,
    /// `b`: list of init, condition, step, body.
    @"for",
    /// `b`: list of init (or none), the hidden variables of the range, its begin and its end,
    /// condition, step, the variable, body. The variables are declarations.
    range_for,
    @"switch",
    /// `a`: value, `b`: upper value or none, `c`: statement.
    case,
    default,
    @"break",
    @"continue",
    @"return",
    /// `a`: the label, or none: then `b` is what `goto *` is given.
    goto,
    label,
    /// `a`: block, `b`: list of handlers. `alt`: the whole body of a constructor or destructor.
    try_block,
    /// `a`: variable or none (`...`), `b`: block. `sub` 1: `@catch`.
    handler,
    asm_stmt,
    /// `a`: a statement that is carried out when the block around ends; `sub` 1: also when an exception
    /// ends it.
    at_exit,
    /// `b`: what is evaluated first, or none; `a`: the call that tells the promise.
    co_return,
    /// In the handler around the body of a coroutine: `a`: the call that tells the promise.
    co_unhandled,
};

pub const CastKind = enum(u8) { c_style, functional, static, dynamic, constant, reinterpret, bit, implicit,
    /// `__builtin_convertvector`: of a vector element by element.
    lanes };

pub const TreeFlags = packed struct(u8) {
    arrow: bool = false,
    braces: bool = false,
    /// Depends on a template parameter; names a pack not expanded.
    dependent: bool = false,
    open_pack: bool = false,
    /// `b` is a list of declarations.
    set: bool = false,
    /// constexpr if; `::new`; `delete[]`; a string's prefix is kept in `sub`; a call that is an
    /// overloaded `=` or `+=`: its operands are computed from right to left.
    alt: bool = false,
    qualified: bool = false,
    /// Its type and conversions are settled.
    checked: bool = false,
};

pub const Tree = struct {
    op: Op,
    category: Category = .prvalue,
    flags: TreeFlags = .{},
    /// lex.Kind of an operator, CastKind, features.Trait, literal.Encoding.
    sub: u8 = 0,
    ty: Type = types.no_type,
    a: u32 = none,
    b: u32 = none,
    c: u32 = none,
    loc: u32 = 0,
    value: u64 = 0,
};

pub const Caps = struct {
    types: types.Caps = .{},
    decls: u32 = 1_000_000,
    scopes: u32 = 400_000,
    funcs: u32 = 500_000,
    classes: u32 = 100_000,
    bases: u32 = 100_000,
    fields: u32 = 200_000,
    templates: u32 = 100_000,
    template_params: u32 = 200_000,
    instances: u32 = 300_000,
    trees: u32 = 4_000_000,
    extra: u32 = 6_000_000,
    strings: u32 = 4_000_000,
    reals: u32 = 50_000,
    objects: u32 = 200_000,
    constants: u32 = 1_000_000,
    stack: u32 = 4_000_000,
    records: u32 = 100_000,
    objc: objc_.Caps = .{},

    pub const small: Caps = .{
        .types = types.small,
        .decls = 8000,
        .scopes = 4000,
        .funcs = 4000,
        .classes = 1000,
        .bases = 1000,
        .fields = 2000,
        .templates = 500,
        .template_params = 1000,
        .instances = 1000,
        .trees = 40_000,
        .extra = 80_000,
        .strings = 300_000,
        .reals = 500,
        .objects = 1000,
        .constants = 20_000,
        .stack = 4000,
        .records = 2000,
        .objc = .small,
    };
};

pub const Unit = struct {
    symbols: *base.Symbols,
    log: *base.Log,
    target: Target,
    options: features.Options,
    tokens: []const pp.Token,
    /// `Preprocessor.warnings`; without it nothing is warned about (warnings.sig).
    warnings: ?*const diagnostic.State = null,
    types: types.Types,
    decls: List(Decl),
    scopes: List(Scope),
    links: List(Link),
    funcs: List(Func),
    classes: List(Class),
    bases: List(Base),
    friends: List(Friend),
    says: List(Says),
    fields: List(Field),
    templates: List(Template),
    template_params: List(TemplateParam),
    instances: List(Instance),
    instance_table: []u32,
    trees: List(Tree),
    extra: List(u32),
    strings: List(u8),
    reals: List(f128),
    /// The values of constexpr objects.
    objects: List(constant.Object),
    constants: List(constant.Cell),
    linkages: List(Linkage),
    /// Of `#pragma weak`.
    weak_names: [256]Sym = undefined,
    weak_count: u32 = 0,
    weak_aliases: [128]WeakAlias = undefined,
    weak_alias_count: u32 = 0,
    /// Of `#pragma redefine_extname`: what the linker shall know the first name as.
    renames: [64][2]Sym = undefined,
    rename_count: u32 = 0,
    coroutines: List(Coroutine),
    /// Data for the runtimes of blocks and Objective-C, each once: `record_table` finds them.
    records: List(records_.Record),
    record_table: []u32,
    /// The classes that stand for all blocks of a type.
    block_types: List(u32),
    objc: objc_.State,
    /// What the source says beside what it means, with `Options.keep`.
    kept: kept_.State,
    /// Working room of one step: candidates, lists being built. Who takes from it gives it back.
    stack: List(u32),
    /// (scope, name) to the newest declaration.
    name_table: []NameSlot,
    names_used: u32 = 0,
    /// Names the compiler looks for itself.
    known: Known,
    std_scope: u32 = none,
    /// `asm` outside of functions: string trees, each with the next one in `c`.
    first_asm: u32 = none,
    last_asm: u32 = none,
    /// For what `Parser.name` remembers: how often packs were named, functions were named whose code
    /// was not asked for, and lambdas were read.
    pack_uses: u32 = 0,
    /// Who knows the lines of the source, and how often a place in it was asked for: site.sig.
    lines: ?*const pp.Preprocessor = null,
    site_uses: u32 = 0,
    unasked: u32 = 0,
    unsure: u32 = 0,
    /// Of all tokens, once it was needed: ms_mangle.sig.
    file_hash: u32 = 0,
    /// What `va_list` is; variadic.sig.
    va_list: Type = types.no_type,
    /// Null when the file has nothing to do with modules: modules.sig.
    mods: ?*modules.State = null,

    const NameSlot = struct { scope: u32, name: Sym, decl: u32 };

    pub const global: u32 = 0;

    pub const Known = struct {
        std: Sym,
        initializer_list: Sym,
        type_info: Sym,
        align_val_t: Sym,
        destroying_delete_t: Sym,
        allocator: Sym,
        allocate: Sym,
        deallocate: Sym,
        nothrow_t: Sym,
        bad_alloc: Sym,
        begin: Sym,
        end: Sym,
        get: Sym,
        tuple_size: Sym,
        tuple_element: Sym,
        value: Sym,
        override: Sym,
        final: Sym,
        main: Sym,
        promise_type: Sym,
        // Words of Visual C++; ms_syntax.sig.
        __uuidof: Sym,
        __if_exists: Sym,
        __if_not_exists: Sym,
        __try: Sym,
        __leave: Sym,
    };

    pub fn init(
        a: *base.Arena,
        symbols: *base.Symbols,
        log: *base.Log,
        target: Target,
        options: features.Options,
        tokens: []const pp.Token,
        caps: Caps,
    ) Error!Unit {
        var size: u32 = 1024;
        while (size < @as(u64, caps.decls) * 2) size *= 2;
        var instance_size: u32 = 1024;
        while (instance_size < @as(u64, caps.instances) * 2) instance_size *= 2;
        var known: Known = undefined;
        inline for (comptime std.meta.fieldNames(Known)) |f| @field(known, f) = try symbols.intern(f);
        var u: Unit = .{
            .symbols = symbols,
            .log = log,
            .target = target,
            .options = options,
            .tokens = tokens,
            .types = try .init(a, target, caps.types),
            .decls = try .init(a, caps.decls),
            .scopes = try .init(a, caps.scopes),
            .links = try .init(a, @max(10_000, caps.decls / 20)),
            .funcs = try .init(a, caps.funcs),
            .classes = try .init(a, caps.classes),
            .bases = try .init(a, caps.bases),
            .friends = try .init(a, @max(20_000, caps.decls / 20)),
            .says = try .init(a, @max(40_000, caps.decls / 20)),
            .fields = try .init(a, caps.fields),
            .templates = try .init(a, caps.templates),
            .template_params = try .init(a, caps.template_params),
            .instances = try .init(a, caps.instances),
            .instance_table = try a.fill(u32, instance_size, none),
            .trees = try .init(a, caps.trees),
            .extra = try .init(a, caps.extra),
            .strings = try .init(a, caps.strings),
            .reals = try .init(a, caps.reals),
            .objects = try .init(a, caps.objects),
            .constants = try .init(a, caps.constants),
            .linkages = try .init(a, @max(4000, caps.decls / 20)),
            .coroutines = try .init(a, @max(4000, caps.decls / 100)),
            .records = try .init(a, if (options.blocks or options.objc) caps.records else 0),
            .record_table = try a.fill(u32, if (options.blocks or options.objc) std.math.ceilPowerOfTwo(u32, 2 * caps.records) catch return error.NoSpace else 1, none),
            .block_types = try .init(a, if (options.blocks) 20_000 else 0),
            .objc = try .init(a, options.objc, caps.objc),
            .kept = try .init(a, options.keep, caps.decls, caps.trees),
            .stack = try .init(a, caps.stack),
            .name_table = try a.fill(NameSlot, size, .{ .scope = none, .name = none, .decl = none }),
            .known = known,
        };
        // Declaration 0 owns the global scope.
        _ = try u.decls.add(.{ .kind = .namespace, .inner = global });
        _ = try u.scopes.add(.{ .kind = .global, .parent = none, .decl = 0 });
        return u;
    }

    pub fn fail(u: *Unit, loc: u32, message: []const u8, arg: Sym) error{Invalid} {
        return u.log.fail(loc, message, arg);
    }
    pub fn text(u: *const Unit, y: Sym) []const u8 {
        return u.symbols.text(y);
    }

    // ---- access ----

    pub fn decl(u: *const Unit, d: u32) *Decl {
        return u.decls.at(d);
    }
    pub fn scope(u: *const Unit, s: u32) *Scope {
        return u.scopes.at(s);
    }
    pub fn funcOf(u: *const Unit, d: u32) *Func {
        return u.funcs.at(u.decl(d).x);
    }
    pub fn classOf(u: *const Unit, d: u32) *Class {
        return u.classes.at(u.decl(d).x);
    }
    pub fn fieldOf(u: *const Unit, d: u32) *Field {
        return u.fields.at(u.decl(d).x);
    }
    /// The word the class template `t` was declared with.
    pub fn templateKey(u: *const Unit, t: u32) ClassKey {
        const r = u.templateOf(t).tokens;
        if (r.start >= r.end) return .class;
        return switch (u.tokens[r.start].kind) {
            .kw_struct => .@"struct",
            .kw_union => .@"union",
            else => .class,
        };
    }
    pub fn templateOf(u: *const Unit, d: u32) *Template {
        return u.templates.at(u.decl(d).x);
    }
    pub fn paramOf(u: *const Unit, d: u32) *TemplateParam {
        return u.template_params.at(u.decl(d).x);
    }
    pub fn tree(u: *const Unit, t: u32) *Tree {
        return u.trees.at(t);
    }
    /// The class a type is, or null.
    pub fn classType(u: *const Unit, t: Type) ?u32 {
        return if (u.types.kind(t) == .record) u.types.node(t).b else null;
    }
    pub fn basesOf(u: *const Unit, class: u32) []Base {
        const c = u.classOf(class);
        return u.bases.items[c.bases..][0..c.nbases];
    }
    pub fn fieldsOf(u: *const Unit, class: u32) []u32 {
        const c = u.classOf(class);
        return u.extra.items[c.fields..][0..c.nfields];
    }
    pub fn paramsOf(u: *const Unit, function: u32) []u32 {
        const f = u.funcOf(function);
        return u.extra.items[f.params..][0..f.nparams];
    }
    /// A list in `extra`: the count, then the items.
    pub fn list(u: *const Unit, l: u32) []u32 {
        if (l == none) return &.{};
        return u.extra.items[l + 1 ..][0..u.extra.items[l]];
    }
    pub fn makeList(u: *Unit, xs: []const u32) Error!u32 {
        const at = try u.extra.add(@intCast(xs.len));
        _ = try u.extra.addAll(xs);
        return at;
    }
    /// What `stack` has from `mark` on becomes a list.
    pub fn popList(u: *Unit, mark: u32) Error!u32 {
        const l = try u.makeList(u.stack.from(mark));
        u.stack.len = mark;
        return l;
    }

    /// The number of a record.
    pub fn record(u: *Unit, kind: records_.Kind, a: u32, b: u32) Error!u32 {
        const mask: u32 = @intCast(u.record_table.len - 1);
        var i = (((a *% 0x9e3779b1) ^ (b *% 0x85ebca6b) ^ (@as(u32, @backingInt(kind)) *% 0xc2b2ae35)) >> 5) & mask;
        while (u.record_table[i] != none) : (i = (i + 1) & mask) {
            const x = u.records.at(u.record_table[i]);
            if (x.kind == kind and x.a == a and x.b == b) return u.record_table[i];
        }
        const n = try u.records.add(.{ .kind = kind, .a = a, .b = b });
        u.record_table[i] = n;
        return n;
    }

    // ---- declarations ----

    pub fn newScope(u: *Unit, kind: ScopeKind, parent: u32, owner: u32) Error!u32 {
        return u.scopes.add(.{ .kind = kind, .parent = parent, .decl = owner });
    }

    fn slotOf(u: *const Unit, s: u32, name: Sym) *NameSlot {
        const mask: u32 = @intCast(u.name_table.len - 1);
        var h = (s *% 0x9e3779b1) ^ (name *% 0x85ebca6b);
        h ^= h >> 15;
        var i = h & mask;
        while (true) : (i = (i + 1) & mask) {
            const e = &u.name_table[i];
            if (e.decl == none or (e.scope == s and e.name == name)) return e;
        }
    }

    /// The newest declaration of `name` that is a member of scope `s`; the others follow by `next`.
    pub fn named(u: *const Unit, s: u32, name: Sym) u32 {
        return u.slotOf(s, name).decl;
    }

    /// Where a name of the namespace `s` was declared: there or in one of its inline namespaces.
    /// `s` when it is in none of them.
    pub fn home(u: *const Unit, s: u32, name: Sym) u32 {
        return u.homeOf(s, name) orelse s;
    }
    fn homeOf(u: *const Unit, s: u32, name: Sym) ?u32 {
        if (u.nextSame(u.named(s, name)) != none) return s;
        if (u.scope(s).kind != .namespace) return null;
        var l = u.scope(s).links;
        while (l != none) : (l = u.links.at(l).next) {
            if (u.links.at(l).inline_child) if (u.homeOf(u.links.at(l).scope, name)) |h| return h;
        }
        return null;
    }

    /// Adds a declaration as a member of its scope, findable by its name if it has one.
    pub fn declare(u: *Unit, d: Decl) Error!u32 {
        const i = try u.decls.add(d);
        if (u.mods != null) try modules.added(u, i);
        if (u.weak_count != 0) u.weaken(i);
        if (u.rename_count != 0) u.rename(i);
        const s = u.scope(d.scope);
        if (s.last == none) s.first = i else u.decl(s.last).sibling = i;
        s.last = i;
        if (d.name != none) try u.makeVisible(d.scope, d.name, i);
        return i;
    }
    /// Whether the linker knows `d` by its name alone, and `#pragma weak` has that name.
    pub fn weaken(u: *Unit, d: u32) void {
        const x = u.decl(d);
        if (x.name == none or std.mem.indexOfScalar(Sym, u.weak_names[0..u.weak_count], x.name) == null) return;
        if (isPlain(x)) x.flags.weak = true;
    }
    fn isPlain(x: *const Decl) bool {
        const global_variable = x.kind == .variable and x.scope == global;
        return global_variable or (x.flags.c_linkage and (x.kind == .function or x.kind == .variable));
    }
    /// The same for `#pragma redefine_extname`.
    pub fn rename(u: *Unit, d: u32) void {
        const x = u.decl(d);
        if (x.name == none or x.asm_name != none or !isPlain(x)) return;
        for (u.renames[0..u.rename_count]) |r| if (r[0] == x.name) {
            x.asm_name = r[1];
        };
    }
    /// A declaration nobody finds by its name.
    pub fn declareUnnamed(u: *Unit, d: Decl) Error!u32 {
        const i = try u.decls.add(d);
        if (u.mods != null) try modules.added(u, i);
        return i;
    }
    /// `d`, or the first one behind it with this name that can be declared again here: the names of
    /// other modules stand between them.
    pub fn nextSame(u: *const Unit, d: u32) u32 {
        return if (u.mods == null) d else modules.next(u, d);
    }
    pub fn makeVisible(u: *Unit, s: u32, name: Sym, d: u32) Error!void {
        const e = u.slotOf(s, name);
        if (e.decl == none) {
            // Half full is enough: an empty slot must remain.
            if (u.names_used >= u.name_table.len / 2) return error.NoSpace;
            u.names_used += 1;
            e.* = .{ .scope = s, .name = name, .decl = d };
        } else {
            u.decl(d).next = e.decl;
            e.decl = d;
        }
    }

    pub fn addLink(u: *Unit, s: u32, to: u32, inline_child: bool) Error!void {
        const p = u.scope(s);
        var l = p.links;
        const by = if (inline_child or (p.kind != .global and p.kind != .namespace)) none else modules.current(u);
        while (l != none) : (l = u.links.at(l).next) if (u.links.at(l).scope == to and u.links.at(l).by == by) return;
        p.links = try u.links.add(.{ .scope = to, .next = p.links, .inline_child = inline_child, .by = by });
    }

    /// Behind using-declarations and namespace aliases.
    pub fn target_of(u: *const Unit, d: u32) u32 {
        var i = d;
        while (true) switch (u.decl(i).kind) {
            .using_shadow, .namespace_alias => {
                // A bound pack of templates stands for no single one.
                if (u.decl(i).a == none) return i;
                i = u.decl(i).a;
            },
            else => return i,
        };
    }

    /// Whether a declaration names a type (for `T(x)`, `T * x`, `a < b`).
    pub fn isType(u: *const Unit, d: u32) bool {
        const x = u.decl(u.target_of(d));
        return switch (x.kind) {
            .alias, .class, .enumeration => true,
            .template_param => u.template_params.at(x.x).kind == .type,
            else => false,
        };
    }

    /// The nearest scope around `s`, itself included, that is a namespace.
    pub fn namespaceAround(u: *const Unit, s: u32) u32 {
        var i = s;
        while (true) {
            const x = u.scope(i);
            if (x.kind == .global or x.kind == .namespace) return i;
            i = x.parent;
        }
    }
    /// The class whose member `d` is, or null.
    pub fn memberOf(u: *const Unit, d: u32) ?u32 {
        const s = u.decl(d).scope;
        if (s == none or u.scope(s).kind != .class) return null;
        return u.scope(s).decl;
    }
    /// Null for nearly all declarations.
    pub fn linkageOf(u: *const Unit, d: u32) ?*Linkage {
        if (!u.decl(d).flags.linkage) return null;
        for (u.linkages.slice()) |*x| if (x.decl == d) return x;
        return null;
    }
    pub fn isStaticMember(u: *const Unit, d: u32) bool {
        return u.memberOf(d) != null and u.decl(d).flags.static;
    }

    // ---- instances ----

    fn instanceHash(u: *const Unit, template: u32, args: types.Args) u32 {
        const h = (template *% 0x9e3779b1) ^ (args *% 0xc2b2ae35);
        return (h ^ (h >> 15)) & @as(u32, @intCast(u.instance_table.len - 1));
    }
    pub fn instance(u: *const Unit, template: u32, args: types.Args) ?u32 {
        var i = u.instance_table[u.instanceHash(template, args)];
        while (i != none) : (i = u.instances.at(i).next) {
            const x = u.instances.at(i);
            if (x.template == template and x.args == args) return i;
        }
        return null;
    }
    pub fn addInstance(u: *Unit, template: u32, args: types.Args, d: u32, loc: u32, state: State) Error!u32 {
        const h = u.instanceHash(template, args);
        const i = try u.instances.add(.{ .template = template, .args = args, .decl = d, .next = u.instance_table[h], .loc = loc, .state = state });
        u.instance_table[h] = i;
        return i;
    }

    // ---- helpers of the parts that make declarations ----

    pub fn newClass(u: *Unit, s: u32, name: Sym, key: ClassKey, loc: u32) Error!u32 {
        const x = try u.classes.add(.{ .decl = u.decls.len, .key = key });
        const d = try u.declare(.{ .kind = .class, .name = name, .loc = loc, .scope = s, .x = x });
        u.decl(d).ty = try u.types.record(d);
        u.decl(d).inner = try u.newScope(.class, s, d);
        return d;
    }
    pub fn newFunction(u: *Unit, d: Decl, f: Func) Error!u32 {
        var y = d;
        y.kind = .function;
        y.x = try u.funcs.add(f);
        return u.declare(y);
    }
    pub fn newNamespace(u: *Unit, parent: u32, name: Sym, is_inline: bool, loc: u32) Error!u32 {
        const d = try u.declare(.{ .kind = .namespace, .name = name, .loc = loc, .scope = parent });
        const s = try u.newScope(.namespace, parent, d);
        u.decl(d).inner = s;
        u.scope(s).is_inline = is_inline;
        if (is_inline or name == none) try u.addLink(parent, s, is_inline);
        if (parent == global and name == u.known.std) u.std_scope = s;
        u.decl(d).flags.internal = name == none or u.decl(u.scope(parent).decl).flags.internal;
        return d;
    }
};

/// A unit without tokens, for tests.
pub fn forTest(a: *base.Arena, symbols: *base.Symbols, log: *base.Log, target: Target) !Unit {
    symbols.* = try .init(a, 8000, 200_000);
    log.* = try .init(a, 100);
    return .init(a, symbols, log, target, .{}, &.{}, .small);
}

test "declarations and scopes" {
    const testkit = @import("testkit.sig");
    var a: base.Arena = .{ .mem = &testkit.memory };
    var symbols: base.Symbols = undefined;
    var log: base.Log = undefined;
    var u = try forTest(&a, &symbols, &log, .{});
    const name = try symbols.intern("f");
    const f = try u.newFunction(.{ .kind = .function, .name = name, .scope = Unit.global }, .{});
    const g = try u.newFunction(.{ .kind = .function, .name = name, .scope = Unit.global }, .{});
    try std.testing.expectEqual(g, u.named(Unit.global, name));
    try std.testing.expectEqual(f, u.decl(g).next);
    const ns = try u.newNamespace(Unit.global, u.known.std, false, 0);
    try std.testing.expectEqual(u.std_scope, u.decl(ns).inner);
    try std.testing.expectEqual(none, u.named(u.std_scope, name));
    const c = try u.newClass(u.std_scope, name, .class, 0);
    try std.testing.expectEqual(c, u.memberOf(try u.declare(.{ .kind = .field, .scope = u.decl(c).inner })).?);
    try std.testing.expectEqual(u.std_scope, u.namespaceAround(u.decl(c).inner));
    const mark = u.stack.len;
    _ = try u.stack.add(4);
    _ = try u.stack.add(5);
    try std.testing.expectEqualSlices(u32, &.{ 4, 5 }, u.list(try u.popList(mark)));
}
