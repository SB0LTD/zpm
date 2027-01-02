#!/usr/bin/env python3
"""Writes src/assembler/arm64_sve_table.sig: SVE, SVE2 and SME of ARM64, as the manual has them.

    python tools/gen_arm64_sve_table.py src/assembler/arm64_sve_table.sig

E(names, pattern, word, sizes, at=..., less=...) is an instruction. The pattern is its assembly, where
    Z5.T Z16:3.h Z5+16.d   a vector register at bit 5; of 3 bits at 16; at 5 and at 16 both
    P10/z P5.T P10:4       a predicate, at 10 and in memory operands of 3 bits, else of 4; PN the same as a counter
    X5 W5 R5 XS5 RS5       a general register; R is W or X by the size of the elements; S: 31 is the stack, XN: no 31
    V0.T Q0.T              a scalar of floating point; a vector of 128 bits
    L0.T*2 L6:4.T*2        a list of vectors one after another; with less than 5 bits the first is a multiple
    M4:3.T*2 M4:2.T*4      a list with vectors 8 or 4 apart, and the bit at 4 of its first
    LP1:3.T*2              a pair of predicates
    U16 U16:2=8            w12 to w15 at 16, or those from w8
    T0:2.s H0:2.s          a tile za0.s; a slice of one, za0h.s, with the direction in bit 15
    T W2 N Q  as a size    the size of the elements, twice it, half, a quarter; b h s d q are fixed
    #name                  a number, see I(); `#=1` is that number itself
    <...>                  may be left out; ' as in `mul' marks words, other signs are themselves
`sizes` says which T there are; its number (b 0, h 1, s 2, d 3) less `less` stands at `at`, 22 if not said.
Each row of the table belongs to one name; the rows of a name are tried in the order they have here.
"""
import re
import sys

T = []
IMMS, INDEX = [], {}


def I(low, high, *parts, scale=1, bias=0, minus=False):
    """A number from low to high: (bias + v / scale), or (bias - v), its bits in `parts` (place, how many),
    the highest first."""
    key = (low, high, scale, bias, minus, parts)
    if key not in INDEX: INDEX[key] = len(IMMS); IMMS.append(key)
    return f'#{INDEX[key]}#'


def optional(p):
    """The patterns that `<...>` makes, the full one first."""
    m = re.search(r'<([^<>]*)>', p)
    if not m: return [p]
    return optional(p[:m.start()] + m[1] + p[m.end():]) + optional(p[:m.start()] + p[m.end():])


WORDS = []
def word(w):
    if w not in WORDS: WORDS.append(w)
    return WORDS.index(w)

# A register that stands at a second place too.
TIES = {'both': (5, (16, 10)), 'twin': (5, (16,)), 'guard': (0, (16,))}
SIZES = {'W2': 'w'}
TOKEN = re.compile(r"""\s*(?:
    (?P<reg>LP|PN|XS|XN|RS|[ZPXWRVQLMUTH])(?P<at>\d+)(?::(?P<bits>\d))?(?:\+(?P<two>\d+))?(?:=(?P<first>\d+))?(?:\.(?P<size>W2|[TNQWbhsdq]))?(?:\*(?P<count>\d))?(?:/(?P<how>[zm]))?
  | \#(?P<imm>\d+)\# | \#=(?P<is>\d+) | @(?P<special>\w+?)(?P<sat>\d*)(?![\w]) | '(?P<word>[\w.]+) | (?P<sign>[\[\],{}:.!]) )""", re.X)


def items(p, sizes, at, less):
    out, i, seen = [], 0, set()
    p = p.strip()
    while i < len(p):
        m = TOKEN.match(p, i)
        assert m and m.end() > i, (p, p[i:])
        i = m.end()
        g = m.groupdict()
        if g['reg']:
            k, a, size = g['reg'], int(g['at']), SIZES.get(g['size'], g['size'] or '-')
            if k in ('Z', 'P', 'PN'):
                bits = int(g['bits'] or (5 if k == 'Z' else 3 if a == 10 else 4))
                arg = bits | (int(g['two'] or 0) << 3 if k == 'Z' else {None: 0, 'z': 1, 'm': 2}[g['how']] << 3)
                name = {'Z': 'z', 'P': 'p', 'PN': 'pn'}[k]
                if (k, a) in seen: name += '_same'
                seen.add((k, a))
                out.append((name, a, size, arg))
            elif k in ('X', 'W', 'R', 'XS', 'XN', 'RS'): out.append((k.lower(), a, '-', 0))
            elif k == 'V': out.append(('v', a, size, 0))
            elif k == 'Q': out.append(('neon', a, size, 0))
            elif k == 'L':
                n = 'list_same' if ('L', a) in seen else 'list'; seen.add(('L', a))
                out.append((n, a, size, int(g['count'] or 1) | int(g['bits'] or 5) << 3))
            elif k == 'LP': out.append(('p_list', a, size, int(g['count']) | int(g['bits'] or 4) << 3))
            elif k == 'M': out.append(('far_list', a, size, int(g['count'])))
            elif k == 'U': out.append(('select', a, '-', int(g['first'] or 12)))
            else: out.append(({'T': 'tile', 'H': 'slice'}[k], a, size, int(g['bits'] or 0)))
        elif g['imm']:
            # The same number twice must have the same value.
            again = IMMS[int(g['imm'])][-1] and any(x[0] == 'imm' and x[3] == int(g['imm']) for x in out)
            out.append(('imm_same' if again else 'imm', 0, '-', int(g['imm'])))
        elif g['is']: out.append(('is', 0, '-', int(g['is'])))
        elif g['special'] == 'pair': out.append(('even', int(g['sat']), '-', 0))
        elif g['special'] in TIES:
            a, b = TIES[g['special']]
            out += [('copy', a or int(g['sat']), '-', x) for x in b]
        elif g['special']: out.append((g['special'], int(g['sat'] or 0), '-', 0))
        elif g['word']: out.append(('word', 0, '-', word(g['word'])))
        else: out.append(('sign', 0, '-', ord(g['sign'])))
    if sizes: out.append(('size', at, '-', sum(1 << 'bhsdq'.index(c) for c in sizes) | less << 5))
    return tuple(out)


FORMS, FINDEX = [], {}


def E(names, p, w, sizes='', at=22, less=0):
    """`names` may be several, each with its own word: E('add sub', p, [w1, w2])."""
    names = names.split()
    words = w if isinstance(w, list) else [w]
    assert len(names) == len(words), names
    for q in optional(p):
        f = items(q, sizes, at, less)
        assert len(f) <= 40
        if f not in FINDEX: FINDEX[f] = len(FORMS); FORMS.append(f)
        for n, x in zip(names, words): T.append((n, FINDEX[f], x))


def S(names, p, w, step, sizes='', at=22, less=0):
    """Names whose words are `step` apart; `-` is a gap."""
    for k, n in enumerate(names.split()):
        if n != '-': E(n, p, w + k * step, sizes, at, less)


A = 'bhsd'
ZZZ = 'Z0.T, Z5.T, Z16.T'
ZPZZ = 'Z0.T, P10/m, Z0.T, Z5.T'
ZPZ = 'Z0.T, P10/m, Z5.T'
ZPZz = 'Z0.T, P10/z, Z5.T'
OP = 1 << 16

# ---------------------------------------------------------------- whole numbers, with a predicate
S('add sub - subr addpt subpt', ZPZZ, 0x04000000, OP, A)
T[:] = [t for t in T if t[0] not in ('addpt', 'subpt')]
S('addpt subpt', ZPZZ, 0x04040000, OP, 'd')
S('smax umax smin umin sabd uabd - - mul - smulh umulh', ZPZZ, 0x04080000, OP, A)
S('sdiv udiv sdivr udivr', ZPZZ, 0x04140000, OP, 'sd')
S('orr eor and bic', ZPZZ, 0x04180000, OP, A)
E('saddv', 'V0.d, P10, Z5.T', 0x04002000, 'bhs'); E('uaddv', 'V0.d, P10, Z5.T', 0x04012000, A)
S('smaxv umaxv sminv uminv', 'V0.T, P10, Z5.T', 0x04082000, OP, A); S('orv eorv andv', 'V0.T, P10, Z5.T', 0x04182000, OP, A)
E('addqv', 'Q0.T, P10, Z5.T', 0x04052000, A); S('smaxqv umaxqv sminqv uminqv', 'Q0.T, P10, Z5.T', 0x040c2000, OP, A); S('orqv eorqv andqv', 'Q0.T, P10, Z5.T', 0x041c2000, OP, A)
E('movprfx', ZPZz, 0x04102000, A); E('movprfx', ZPZ, 0x04112000, A); E('movprfx', 'Z0, Z5', 0x0420bc00)
S('mla mls', 'Z0.T, P10/m, Z5.T, Z16.T', 0x04004000, 0x2000, A); S('mad msb', 'Z0.T, P10/m, Z16.T, Z5.T', 0x0400c000, 0x2000, A)
for n, k in (('asr', 0), ('lsr', 1), ('asrd', 4), ('srshr', 12), ('urshr', 13)): E(n, 'Z0.T, P10/m, Z0.T, @right5', 0x04008000 + k * OP, A, 32)
for n, k in (('lsl', 3), ('sqshl', 6), ('uqshl', 7), ('sqshlu', 15)): E(n, 'Z0.T, P10/m, Z0.T, @left5', 0x04008000 + k * OP, A, 32)
S('asr lsr - lsl asrr lsrr - lslr', ZPZZ, 0x04108000, OP, A); S('asr lsr - lsl', 'Z0.T, P10/m, Z0.T, Z5.d', 0x04188000, OP, 'bhs')
for n, k, s in (('sxtb', 0, 'hsd'), ('uxtb', 1, 'hsd'), ('sxth', 2, 'sd'), ('uxth', 3, 'sd'), ('sxtw', 4, 'd'), ('uxtw', 5, 'd'), ('abs', 6, A), ('neg', 7, A),
                ('cls', 8, A), ('clz', 9, A), ('cnt', 10, A), ('cnot', 11, A), ('fabs', 12, 'hsd'), ('fneg', 13, 'hsd'), ('not', 14, A)):
    E(n, ZPZ, 0x0410a000 + k * OP, s); E(n, ZPZz, 0x0400a000 + k * OP, s)

# ---------------------------------------------------------------- whole numbers, without
S('add sub - - sqadd uqadd sqsub uqsub', ZZZ, 0x04200000, 0x400, A); S('addpt subpt', ZZZ, 0x04200800, 0x400, 'd')
S('and orr eor bic', 'Z0.d, Z5.d, Z16.d', 0x04203000, 0x400000); E('mov', 'Z0.d, Z5+16.d', 0x04603000)
S('eor3 bcax', 'Z0.d, Z0.d, Z16.d, Z5.d', 0x04203800, 0x400000); S('bsl bsl1n bsl2n nbsl', 'Z0.d, Z0.d, Z16.d, Z5.d', 0x04203c00, 0x400000)
E('xar', 'Z0.T, Z0.T, Z5.T, @right16', 0x04203400, A, 32)
s5, s16 = I(-16, 15, (5, 5)), I(-16, 15, (16, 5))
E('index', f'Z0.T, {s5}, {s16}', 0x04204000, A); E('index', f'Z0.T, R5, {s16}', 0x04204400, A); E('index', f'Z0.T, {s5}, R16', 0x04204800, A); E('index', 'Z0.T, R5, R16', 0x04204c00, A)
s6 = I(-32, 31, (5, 6))
E('addvl addpl addsvl addspl', f'XS0, XS16, {s6}', [0x04205000, 0x04605000, 0x04205800, 0x04605800]); E('rdvl rdsvl', f'X0, {s6}', [0x04bf5000, 0x04bf5800])
S('mul - smulh umulh sqdmulh sqrdmulh', ZZZ, 0x04206000, 0x400, A); E('pmul', ZZZ, 0x04206400, 'b'); S('addqp addsubp', ZZZ, 0x04207800, 0x400, A)
S('asr lsr - lsl', 'Z0.T, Z5.T, Z16.d', 0x04208000, 0x400, 'bhs'); S('asr lsr', 'Z0.T, Z5.T, @right16', 0x04209000, 0x400, A, 32); E('lsl', 'Z0.T, Z5.T, @left16', 0x04209c00, A, 32)
msz = I(1, 3, (10, 2))
E('adr', f"Z0.d, [Z5.d, Z16.d, 'sxtw<{msz}>]", 0x0420a000); E('adr', f"Z0.d, [Z5.d, Z16.d, 'uxtw<{msz}>]", 0x0460a000)
for s, w in (('s', 0x04a0a000), ('d', 0x04e0a000)): E('adr', f"Z0.{s}, [Z5.{s}, Z16.{s}<, 'lsl {msz}>]", w)
E('ftssel', ZZZ, 0x0420b000, 'hsd'); E('fexpa', 'Z0.T, Z5.T', 0x0420b800, 'hsd')

# How many elements there are, by a pattern.
MUL = "'mul " + I(1, 16, (16, 4), bias=-1)
for k, (s, e) in enumerate(zip('bhwd', A)):
    z = k << 22
    # Without a pattern it is `all`, 31.
    for p, w in ((f', @pattern5<, {MUL}>', 0), ('', 31 << 5)):
        E('cnt' + s, 'X0' + p, 0x0420e000 + z + w); S(f'inc{s} dec{s}', 'X0' + p, 0x0430e000 + z + w, 0x400)
        S(f'sqinc{s} - sqdec{s}', 'X0, W0' + p, 0x0420f000 + z + w, 0x400); S(f'- uqinc{s} - uqdec{s}', 'W0' + p, 0x0420f000 + z + w, 0x400)
        S(f'sqinc{s} uqinc{s} sqdec{s} uqdec{s}', 'X0' + p, 0x0430f000 + z + w, 0x400)
        if k:
            S(f'sqinc{s} uqinc{s} sqdec{s} uqdec{s}', f'Z0.{e}' + p, 0x0420c000 + z + w, 0x400); S(f'inc{s} dec{s}', f'Z0.{e}' + p, 0x0430c000 + z + w, 0x400)

# ---------------------------------------------------------------- numbers in the instruction, and moves
for k, (n, inv) in enumerate((('orr', 'orn'), ('eor', 'eon'), ('and', 'bic'))):
    E(n, 'Z0.T, Z0.T, @mask5', 0x05000000 + (k << 22), A, 32); E(inv, 'Z0.T, Z0.T, @unmask5', 0x05000000 + (k << 22), A, 32)
E('dupm', 'Z0.T, @mask5', 0x05c00000, A, 32)
for n in ('cpy', 'mov'): E(n, 'Z0.T, P16/z, @signed5', 0x05100000, A); E(n, 'Z0.T, P16/m, @signed5', 0x05104000, A)
for n in ('fcpy', 'fmov'): E(n, 'Z0.T, P16/m, @float5', 0x0510c000, 'hsd')
E('fmov', 'Z0.T, P16/m, @zero', 0x05104000, 'hsd')
for n in ('dup', 'mov'): E(n, 'Z0.T, @signed5', 0x2538c000, A)
E('mov', 'Z0.T, @mask5', 0x05c00000, A, 32)
for n in ('fdup', 'fmov'): E(n, 'Z0.T, @float5', 0x2539c000, 'hsd')
E('fmov', 'Z0.T, @zero', 0x2538c000, 'hsd')
S('add sub - subr sqadd uqadd sqsub uqsub', 'Z0.T, Z0.T, @unsigned5', 0x2520c000, OP, A)
S('smax - smin', f'Z0.T, Z0.T, {I(-128, 127, (5, 8))}', 0x2528c000, OP, A); S('umax - umin', f'Z0.T, Z0.T, {I(0, 255, (5, 8))}', 0x2529c000, OP, A); E('mul', f'Z0.T, Z0.T, {I(-128, 127, (5, 8))}', 0x2530c000, A)
ext = I(0, 255, (16, 5), (10, 3))
E('ext', f'Z0.b, Z0.b, Z5.b, {ext}', 0x05200000); E('ext', f'Z0.b, L5.b*2, {ext}', 0x05600000); E('extq', f'Z0.b, Z0.b, Z5.b, {I(0, 15, (16, 4))}', 0x05602400)
for n in ('dup', 'mov'):
    E(n, 'Z0.T, RS5', 0x05203800, A); E(n, 'Z0.T, Z5.T[@element22]', 0x05202000, 'bhsdq', 32)
    E('cpy' if n == 'dup' else n, 'Z0.T, P10/m, RS5', 0x0528a000, A); E('cpy' if n == 'dup' else n, 'Z0.T, P10/m, V5.T', 0x05208000, A)
for k, s in enumerate('bhsdq'): E('mov', f'Z0.{s}, V5.{s}', 0x05202000 + (0x10000 << k))
E('dupq', 'Z0.T, Z5.T[@element16]', 0x05202400, A, 32)
E('insr', 'Z0.T, R5', 0x05243800, A); E('insr', 'Z0.T, V5.T', 0x05343800, A); E('rev', 'Z0.T, Z5.T', 0x05383800, A)
S('sunpklo sunpkhi uunpklo uunpkhi', 'Z0.T, Z5.N', 0x05303800, OP, 'hsd')
E('tbl', 'Z0.T, L5.T*1, Z16.T', 0x05203000, A); E('tbl', 'Z0.T, L5.T*2, Z16.T', 0x05202800, A); E('tbx', ZZZ, 0x05202c00, A); E('tbxq', ZZZ, 0x05203400, A); E('tblq', 'Z0.T, L5.T*1, Z16.T', 0x4400f800, A)
S('zip1 zip2 uzp1 uzp2 trn1 trn2', 'P0.T, P5.T, P16.T', 0x05204000, 0x400, A); S('zip1 zip2 uzp1 uzp2 trn1 trn2', ZZZ, 0x05206000, 0x400, A)
S('zip1 zip2 uzp1 uzp2 - - trn1 trn2', 'Z0.q, Z5.q, Z16.q', 0x05a00000, 0x400); S('zipq1 zipq2 uzpq1 uzpq2', ZZZ, 0x4400e000, 0x400, A)
E('rev', 'P0.T, P5.T', 0x05344000, A); E('punpklo punpkhi', 'P0.h, P5.b', [0x05304000, 0x05314000])
E('compact', 'Z0.T, P10, Z5.T', 0x05218000, A); E('expand', 'Z0.T, P10, Z5.T', 0x05318000, A)
S('lasta lastb', 'V0.T, P10, Z5.T', 0x05228000, OP, A); S('lasta lastb', 'R0, P10, Z5.T', 0x0520a000, OP, A)
S('clasta clastb', 'Z0.T, P10, Z0.T, Z5.T', 0x05288000, OP, A); S('clasta clastb', 'V0.T, P10, V0.T, Z5.T', 0x052a8000, OP, A); S('clasta clastb', 'R0, P10, R0, Z5.T', 0x0530a000, OP, A)
for n, w, s in (('revb', 0x05248000, 'hsd'), ('revh', 0x05258000, 'sd'), ('revw', 0x05268000, 'd'), ('rbit', 0x05278000, A)): E(n, ZPZ, w, s); E(n, ZPZz, w + 0x2000, s)
E('splice', 'Z0.T, P10, Z0.T, Z5.T', 0x052c8000, A); E('splice', 'Z0.T, P10, L5.T*2', 0x052d8000, A)
E('revd', 'Z0.q, P10/m, Z5.q', 0x052e8000); E('revd', 'Z0.q, P10/z, Z5.q', 0x052ea000)
E('sel', 'Z0.T, P10:4, Z5.T, Z16.T', 0x0520c000, A); E('mov', 'Z0+16.T, P10:4/m, Z5.T', 0x0520c000, A)
for s, w, n in (('b', 0x052a3800, 0), ('h', 0x052c3800, 1), ('s', 0x05683800, 2), ('d', 0x05a83800, 3)):
    ix = '' if n == 0 else '[' + I(0, (1 << n) - 1, *([(17, n)] if n < 3 else [(22, 1), (17, 2)])) + ']'
    E('pmov', f'P0.{s}, Z5{ix}', w); E('pmov', f'Z0{ix}, P5.{s}', w + 0x10000)
    if n: E('pmov', f'P0.{s}, Z5', w); E('pmov', f'Z0, P5.{s}', w + 0x10000)

# ---------------------------------------------------------------- comparing, and predicates
PZZ = 'P0.T, P10/z, Z5.T, Z16.T'
for n, back, w in (('cmphs', 'cmpls', 0x24000000), ('cmphi', 'cmplo', 0x24000010), ('cmpge', 'cmple', 0x24008000), ('cmpgt', 'cmplt', 0x24008010), ('cmpeq', '', 0x2400a000), ('cmpne', '', 0x2400a010)):
    E(n, PZZ, w, A)
    if back: E(back, 'P0.T, P10/z, Z16.T, Z5.T', w, A)
for n, w in dict(cmpeq=0x2000, cmpne=0x2010, cmpge=0x4000, cmpgt=0x4010, cmplt=0x6000, cmple=0x6010, cmphs=0xc000, cmphi=0xc010, cmplo=0xe000, cmpls=0xe010).items(): E(n, 'P0.T, P10/z, Z5.T, Z16.d', 0x24000000 + w, 'bhs')
u7 = I(0, 127, (14, 7))
for n, w in dict(cmphs=0, cmphi=0x10, cmplo=0x2000, cmpls=0x2010).items(): E(n, f'P0.T, P10/z, Z5.T, {u7}', 0x24200000 + w, A)
for n, w in dict(cmpge=0, cmpgt=0x10, cmplt=0x2000, cmple=0x2010, cmpeq=0x8000, cmpne=0x8010).items(): E(n, f'P0.T, P10/z, Z5.T, {s16}', 0x25000000 + w, A)
PPP = 'P0.b, P10:4/z, P5.b, P16.b'
for n, w in (('and', 0x25004000), ('bic', 0x25004010), ('eor', 0x25004200), ('orr', 0x25804000), ('orn', 0x25804010), ('nor', 0x25804200), ('nand', 0x25804210), ('brkpa', 0x2500c000), ('brkpb', 0x2500c010)):
    E(n, PPP, w); E(n + 's', PPP, w + 0x400000)
E('sel', 'P0.b, P10:4, P5.b, P16.b', 0x25004210)
# mov and not are those with a register twice.
for s, w in (('', 0), ('s', 0x400000)):
    E('mov' + s, 'P0.b, P5.b@both5', 0x25804000 + w); E('mov' + s, 'P0.b, P10:4/z, P5.b@twin5', 0x25004000 + w); E('not' + s, 'P0.b, P10:4/z, P5.b@guard10', 0x25004200 + w)
    E('brka' + s, 'P0.b, P10:4/z, P5.b', 0x25104000 + w); E('brkb' + s, 'P0.b, P10:4/z, P5.b', 0x25904000 + w); E('brkn' + s, 'P0.b, P10:4/z, P5.b, P0.b', 0x25184000 + w)
    E('ptrue' + s, 'P0.T, @pattern5', 0x2518e000 + (w and OP), A); E('ptrue' + s, 'P0.T', 0x2518e3e0 + (w and OP), A); E('rdffr' + s, 'P0.b, P5/z', 0x2518f000 + w)
E('mov', 'P0.b, P10:4/m, P5.b@guard0', 0x25004210); E('brka brkb', 'P0.b, P10:4/m, P5.b', [0x25104010, 0x25904010])
E('ptest', 'P10:4, P5.b', 0x2550c000); E('pfirst', 'P0.b, P5, P0.b', 0x2558c000); E('pfalse', 'P0.b', 0x2518e400); E('rdffr', 'P0.b', 0x2519f000); E('pnext', 'P0.T, P5, P0.T', 0x2519c400, A)
S('cntp firstp lastp', 'X0, P10:4, P5.T', 0x25208000, OP, A); E('cntp', "X0, PN5.T, 'vlx2", 0x25208200, A); E('cntp', "X0, PN5.T, 'vlx4", 0x25208600, A)
S('sqincp uqincp sqdecp uqdecp incp decp', 'Z0.T, P5.T', 0x25288000, OP, 'hsd'); S('sqincp uqincp sqdecp uqdecp', 'X0, P5.T', 0x25288c00, OP, A); S('sqincp - sqdecp', 'X0, P5.T, W0', 0x25288800, OP, A); S('- uqincp - uqdecp', 'W0, P5.T', 0x25288800, OP, A)
S('incp decp', 'X0, P5.T', 0x252c8800, OP, A); E('wrffr', 'P5.b', 0x25289000); E('setffr', '', 0x252c9000)
for k, n in enumerate('whilege whilegt whilelt whilele whilehs whilehi whilelo whilels'.split()):
    w = (k >> 1 << 10) | (k & 1) << 4
    E(n, 'P0.T, W5, W16', 0x25200000 + w, A); E(n, 'P0.T, X5, X16', 0x25201000 + w, A)
    E(n, 'LP1:3.T*2, X5, X16', 0x25205010 + (w & 0xc00) + (w >> 4 & 1), A)
    for v in (2, 4): E(n, f"PN0:3.T, X5, X16, 'vlx{v}", 0x25204010 + (w & 0xc00) + (w >> 1 & 8) + (0x2000 if v == 4 else 0), A)
for n, w in (('ctermeq', 0), ('ctermne', 0x10)): E(n, 'W5, W16', 0x25a02000 + w); E(n, 'X5, X16', 0x25e02000 + w)
E('whilewr whilerw', 'P0.T, X5, X16', [0x25203000, 0x25203010], A)
E('ptrue', 'PN0:3.T', 0x25207810, A); E('pext', f'P0.T, PN5:3[{I(0, 3, (8, 2))}]', 0x25207010, A); E('pext', f'LP0:4.T*2, PN5:3[{I(0, 1, (8, 1))}]', 0x25207410, A)
for k, s in enumerate(A):
    ps = [(22, 2), (19, 2)] if k == 0 else [(22, 2), (20, 1)] if k == 1 else [(22, 2)] if k == 2 else [(23, 1)]
    w = (1 << 18) << k if k < 3 else 1 << 22
    E('psel', f'P0, P10:4, P5.{s}[U16:2, {I(0, (16 >> k) - 1, *ps)}]', 0x25204000 + w)

# ---------------------------------------------------------------- whole numbers of SVE2
S('smlalb smlalt umlalb umlalt smlslb smlslt umlslb umlslt sqdmlalb sqdmlalt sqdmlslb sqdmlslt', 'Z0.T, Z5.N, Z16.N', 0x44004000, 0x400, 'hsd'); S('sqrdmlah sqrdmlsh', ZZZ, 0x44007000, 0x400, A)
S('sdot udot sqdmlalbt sqdmlslbt', 'Z0.T, Z5.Q, Z16.Q', 0x44000000, 0x400, 'sd')
T[:] = [t for t in T if t[0] not in ('sqdmlalbt', 'sqdmlslbt')]
S('sqdmlalbt sqdmlslbt', 'Z0.T, Z5.N, Z16.N', 0x44000800, 0x400, 'hsd')
S('sdot udot', 'Z0.s, Z5.h, Z16.h', 0x4400c800, 0x400); E('usdot', 'Z0.s, Z5.b, Z16.b', 0x44807800); S('sdot udot', 'Z0.h, Z5.b, Z16.b', 0x44400000, 0x400)
S('sclamp uclamp', ZZZ, 0x4400c000, 0x400, A)
rot = '@turn'
E('cdot', f'Z0.T, Z5.Q, Z16.Q, {rot}10', 0x44001000, 'sd'); E('cmla sqrdcmlah', f'Z0.T, Z5.T, Z16.T, {rot}10', [0x44002000, 0x44003000], A)
S('shadd uhadd shsub uhsub srhadd urhadd shsubr uhsubr sqadd uqadd sqsub uqsub suqadd usqadd sqsubr uqsubr', ZPZZ, 0x44108000, OP, A)
S('srshl urshl - - srshlr urshlr sqshl uqshl sqrshl uqrshl sqshlr uqshlr sqrshlr uqrshlr', ZPZZ, 0x44028000, OP, A)
S('sadalp uadalp', 'Z0.T, P10/m, Z5.N', 0x4404a000, OP, 'hsd'); S('addp - - smaxp umaxp sminp uminp', ZPZZ, 0x4411a000, OP, A); E('subp', ZPZZ, 0x4410a000, A)
for n, k, s in (('urecpe', 0, 's'), ('ursqrte', 1, 's'), ('sqabs', 8, A), ('sqneg', 9, A)): E(n, ZPZ, 0x4400a000 + k * OP, s); E(n, ZPZz, 0x4402a000 + k * OP, s)
S('saddlb saddlt uaddlb uaddlt ssublb ssublt usublb usublt - - - - sabdlb sabdlt uabdlb uabdlt', 'Z0.T, Z5.N, Z16.N', 0x45000000, 0x400, 'hsd')
S('saddwb saddwt uaddwb uaddwt ssubwb ssubwt usubwb usubwt', 'Z0.T, Z5.T, Z16.N', 0x45004000, 0x400, 'hsd')
S('sqdmullb sqdmullt - - smullb smullt umullb umullt saddlbt - ssublbt ssubltb', 'Z0.T, Z5.N, Z16.N', 0x45006000, 0x400, 'hsd')
S('pmullb pmullt', 'Z0.T, Z5.N, Z16.N', 0x45006800, 0x400, 'hd'); S('pmullb pmullt', 'Z0.q, Z5.d, Z16.d', 0x45006800, 0x400)
S('eorbt eortb', ZZZ, 0x45009000, 0x400, A); S('bext bdep bgrp', ZZZ, 0x4500b000, 0x400, A)
S('smmla - usmmla ummla', 'Z0.s, Z5.b, Z16.b', 0x45009800, 0x400000)
S('sshllb sshllt ushllb ushllt', 'Z0.W2, Z5.T, @left16', 0x4500a000, 0x400, 'bhs', 32); S('sxtlb sxtlt uxtlb uxtlt', 'Z0.T, Z5.N', 0x4500a000, 0x400, 'hsd', 32)
T[:] = [t for t in T if t[0] not in ('sxtlb', 'sxtlt', 'uxtlb', 'uxtlt')]
S('sabalb sabalt uabalb uabalt', 'Z0.T, Z5.N, Z16.N', 0x4500c000, 0x400, 'hsd')
S('adclb adclt', ZZZ, 0x4500d000, 0x400, 'sd', 22, 2); S('sbclb sbclt', ZZZ, 0x4580d000, 0x400, 'sd', 22, 2)
E('cadd sqcadd', f'Z0.T, Z0.T, Z5.T, @quarter10', [0x4500d800, 0x4501d800], A)
S('ssra usra srsra ursra sri', 'Z0.T, Z5.T, @right16', 0x4500e000, 0x400, A, 32); E('sli', 'Z0.T, Z5.T, @left16', 0x4500f400, A, 32); S('saba uaba', ZZZ, 0x4500f800, 0x400, A)
for k, n in enumerate(('sqxtnb', 'sqxtnt', 'uqxtnb', 'uqxtnt', 'sqxtunb', 'sqxtunt')): [E(n, f'Z0.{s}, Z5.{l}', w + k * 0x400) for s, l, w in (('b', 'h', 0x45284000), ('h', 's', 0x45304000), ('s', 'd', 0x45604000))]
S('sqshrunb sqshrunt sqrshrunb sqrshrunt shrnb shrnt rshrnb rshrnt sqshrnb sqshrnt sqrshrnb sqrshrnt uqshrnb uqshrnt uqrshrnb uqrshrnt', 'Z0.T, Z5.W2, @right16', 0x45200000, 0x400, 'bhs', 32)
S('addhnb addhnt raddhnb raddhnt subhnb subhnt rsubhnb rsubhnt', 'Z0.N, Z5.T, Z16.T', 0x45206000, 0x400, 'hsd')
E('match nmatch', PZZ, [0x45208000, 0x45208010], 'bh'); E('histseg', ZZZ, 0x4520a000, 'b'); E('histcnt', 'Z0.T, P10/z, Z5.T, Z16.T', 0x4520c000, 'sd')
E('aesmc aesimc', 'Z0.b, Z0.b', [0x4520e000, 0x4520e400]); E('aese aesd', 'Z0.b, Z0.b, Z5.b', [0x4522e000, 0x4522e400]); E('sm4e', 'Z0.s, Z0.s, Z5.s', 0x4523e000); E('sm4ekey', 'Z0.s, Z5.s, Z16.s', 0x4520f000); E('rax1', 'Z0.d, Z5.d, Z16.d', 0x4520f400)
for c, z, at in ((2, 0x45220000, '6:4'), (4, 0x45260000, '7:3')):
    q = I(0, 3, (19, 2))
    for n, w in (('aese', 0xe800), ('aesd', 0xec00), ('aesemc', 0xe800 + OP), ('aesdimc', 0xec00 + OP)): pass
S('sqcvtn uqcvtn sqcvtun', 'Z0.h, L6:4.s*2', 0x45314000, 0x800)
n16 = I(1, 16, (16, 4), bias=16, minus=True)
E('sqrshrn uqrshrn sqrshrun', f'Z0.h, L6:4.s*2, {n16}', [0x45b02800, 0x45b03800, 0x45b00800])

# With one element of the last register. The index of an h has 3 bits, of an s 2 and of a d 1.
xh = f'Z16:3.h[{I(0, 7, (22, 1), (19, 2))}]'; xs = f'Z16:3.s[{I(0, 3, (19, 2))}]'; xd = f'Z16:4.d[{I(0, 1, (20, 1))}]'
i2 = I(0, 3, (19, 2)); i1 = I(0, 1, (20, 1)); h3 = I(0, 7, (19, 2), (11, 1)); s2 = I(0, 3, (20, 1), (11, 1)); b4 = I(0, 15, (19, 2), (10, 2)); b3 = I(0, 7, (19, 2), (11, 1))
def indexed(names, w, step=0x400):
    for s, x, z in (('h', xh, 0), ('s', xs, 0x800000), ('d', xd, 0xc00000)): S(names, f'Z0.{s}, Z5.{s}, {x}', w + z, step)
def longer(names, w, step=0x400):
    S(names, f'Z0.s, Z5.h, Z16:3.h[{h3}]', w + 0x800000, step); S(names, f'Z0.d, Z5.s, Z16:4.s[{s2}]', w + 0xc00000, step)
S('sdot udot', f'Z0.s, Z5.b, Z16:3.b[{i2}]', 0x44a00000, 0x400); S('sdot udot', f'Z0.d, Z5.h, Z16:4.h[{i1}]', 0x44e00000, 0x400); S('usdot sudot', f'Z0.s, Z5.b, Z16:3.b[{i2}]', 0x44a01800, 0x400)
S('sdot udot', f'Z0.s, Z5.h, Z16:3.h[{i2}]', 0x4480c800, 0x400); S('sdot udot', f'Z0.h, Z5.b, Z16:3.b[{I(0, 7, (22, 1), (19, 2))}]', 0x44200000, 0x400)
indexed('mla mls', 0x44200800); indexed('sqrdmlah sqrdmlsh', 0x44201000); indexed('sqdmulh sqrdmulh mul', 0x4420f000)
for k, n in enumerate('sqdmlal sqdmlsl - - - - smlal umlal smlsl umlsl smull umull sqdmull'.split()):
    if n != '-': longer(f'{n}b {n}t', 0x44202000 + k * 0x1000)
for n, w, r in (('cdot', 0x4000, 0),): E(n, f'Z0.s, Z5.b, Z16:3.b[{i2}], {rot}10', 0x44a04000); E(n, f'Z0.d, Z5.h, Z16:4.h[{i1}], {rot}10', 0x44e04000)
for n, w in (('cmla', 0x44a06000), ('sqrdcmlah', 0x44a07000)): E(n, f'Z0.h, Z5.h, Z16:3.h[{i2}], {rot}10', w); E(n, f'Z0.s, Z5.s, Z16:4.s[{i1}], {rot}10', w + 0x400000)

# Tables of 2, 4 and 6 bits.
E('luti2', f'Z0.b, L5.b*1, Z16[{I(0, 3, (22, 2))}]', 0x4520b000); E('luti2', f'Z0.h, L5.h*1, Z16[{I(0, 7, (22, 2), (12, 1))}]', 0x4520a800)
E('luti4', f'Z0.b, L5.b*1, Z16[{I(0, 1, (23, 1))}]', 0x4560a400); E('luti4', f'Z0.h, L5.h*1, Z16[{I(0, 3, (22, 2))}]', 0x4520bc00); E('luti4', f'Z0.h, L5.h*2, Z16[{I(0, 3, (22, 2))}]', 0x4520b400)
E('luti6', 'Z0.b, L5.b*2, Z16', 0x4520ac00); E('luti6', f'Z0.h, L5.h*2, Z16[{I(0, 1, (23, 1))}]', 0x4560ac00)

# ---------------------------------------------------------------- floating point
F = 'hsd'
S('fadd fsub fmul ftsmul - - frecps frsqrts', ZZZ, 0x65000000, 0x400, F); S('bfadd bfsub bfmul', 'Z0.h, Z5.h, Z16.h', 0x65000000, 0x400)
S('fadd fsub fmul fsubr fmaxnm fminnm fmax fmin fabd fscale fmulx - fdivr fdiv famax famin', ZPZZ, 0x65008000, OP, F)
S('bfadd bfsub bfmul - bfmaxnm bfminnm bfmax bfmin - bfscale', 'Z0.h, P10/m, Z0.h, Z5.h', 0x65008000, OP)
S('fadd fsub - fsubr', 'Z0.T, P10/m, Z0.T, @half5', 0x65188000, OP, F); E('fmul', 'Z0.T, P10/m, Z0.T, @two5', 0x651a8000, F); S('fmaxnm fminnm fmax fmin', 'Z0.T, P10/m, Z0.T, @one5', 0x651c8000, OP, F)
E('ftmad', f'Z0.T, Z0.T, Z5.T, {I(0, 7, (16, 3))}', 0x65108000, F)
S('faddv - - - fmaxnmv fminnmv fmaxv fminv', 'V0.T, P10, Z5.T', 0x65002000, OP, F); S('faddqv - - - fmaxnmqv fminnmqv fmaxqv fminqv', 'Q0.T, P10, Z5.T', 0x6410a000, OP, F); E('fadda', 'V0.T, P10, V0.T, Z5.T', 0x65182000, F)
S('frecpe frsqrte', 'Z0.T, Z5.T', 0x650e3000, OP, F)
for n, w in dict(fcmge=0x65102000, fcmgt=0x65102010, fcmlt=0x65112000, fcmle=0x65112010, fcmeq=0x65122000, fcmne=0x65132000).items(): E(n, 'P0.T, P10/z, Z5.T, @zero', w, F)
for n, back, w in (('fcmge', 'fcmle', 0x4000), ('fcmgt', 'fcmlt', 0x4010), ('fcmeq', '', 0x6000), ('fcmne', '', 0x6010), ('fcmuo', '', 0xc000), ('facge', 'facle', 0xc010), ('facgt', 'faclt', 0xe010)):
    E(n, PZZ, 0x65000000 + w, F)
    if back: E(back, 'P0.T, P10/z, Z16.T, Z5.T', 0x65000000 + w, F)
for k, n in enumerate('frintn frintp frintm frintz frinta - frintx frinti'.split()):
    if n != '-': E(n, ZPZ, 0x6500a000 + k * OP, F); E(n, ZPZz, 0x64188000 + (k & 3) * 0x2000 + (k >> 2) * OP, F)
S('frecpx fsqrt', ZPZ, 0x650ca000, OP, F); S('frecpx fsqrt', ZPZz, 0x641b8000, 0x2000, F)
S('fmla fmls fnmla fnmls', 'Z0.T, P10/m, Z5.T, Z16.T', 0x65200000, 0x2000, F); S('fmad fmsb fnmad fnmsb', 'Z0.T, P10/m, Z5.T, Z16.T', 0x65208000, 0x2000, F); S('bfmla bfmls', 'Z0.h, P10/m, Z5.h, Z16.h', 0x65200000, 0x2000)
def convert(n, d, s, w, zero=None):
    E(n, f'Z0.{d}, P10/m, Z5.{s}', w)
    if zero: E(n, f'Z0.{d}, P10/z, Z5.{s}', zero)
def zeroed(w):
    """The form that clears the other elements has the lowest 2 bits of the operation at 13."""
    return (w & 0xffc00000) - 0x01000000 + (((w >> 18) & 7) | 0x18 - 0x18) * 0x40000
for d, s, w in (('h', 's', 0x6588), ('s', 'h', 0x6589), ('h', 'd', 0x65c8), ('d', 'h', 0x65c9), ('s', 'd', 0x65ca), ('d', 's', 0x65cb)):
    convert('fcvt', d, s, (w << 16) + 0xa000, 0x64000000 + ((w & 0xc0) << 16) + 0x1a8000 + (w & 3) * 0x2000)
convert('bfcvt', 'h', 's', 0x658aa000, 0x649ac000); convert('fcvtx', 's', 'd', 0x650aa000, 0x641ac000)
for d, s, w in (('h', 'h', 0x6552), ('h', 's', 0x6554), ('h', 'd', 0x6556), ('s', 's', 0x6594), ('d', 's', 0x65d0), ('s', 'd', 0x65d4), ('d', 'd', 0x65d6)):
    op = w & 0x3f - 0x10 if 0 else (w & 0xf)
    for u, n in enumerate(('scvtf', 'ucvtf')):
        o = op + u
        convert(n, d, s, (w + u << 16) + 0xa000, 0x641c8000 + ((w & 0xc0) << 16) + (o >> 2) * OP + (o & 3) * 0x2000)
for d, s, w in (('h', 'h', 0x655a), ('s', 'h', 0x655c), ('d', 'h', 0x655e), ('s', 's', 0x659c), ('s', 'd', 0x65d8), ('d', 's', 0x65dc), ('d', 'd', 0x65de)):
    for u, n in enumerate(('fcvtzs', 'fcvtzu')):
        o = (w & 7) + u
        convert(n, d, s, (w + u << 16) + 0xa000, 0x641e8000 + ((w & 0xc0) << 16) + (o >> 2) * OP + (o & 3) * 0x2000)
for k, s in enumerate('hsd', 1): convert('flogb', s, s, 0x6518a000 + (k << 17), 0x641e8000 + (k << 13))
for k, n in enumerate(('frint32z', 'frint32x', 'frint64z', 'frint64x')):
    for j, s in enumerate('sd'): convert(n, s, s, 0x6510a000 + (k >> 1 << 18) + (j << 17) + (k & 1) * OP, 0x641c8000 + (k >> 1) * OP + (j << 14) + (k & 1) * 0x2000)
for n, d, s, w in (('fcvtnt', 'h', 's', 0x6488a000), ('fcvtnt', 's', 'd', 0x64caa000), ('fcvtlt', 's', 'h', 0x6489a000), ('fcvtlt', 'd', 's', 0x64cba000), ('fcvtxnt', 's', 'd', 0x640aa000), ('bfcvtnt', 'h', 's', 0x648aa000)): convert(n, d, s, w, w - 0x80000)
S('faddp - - - fmaxnmp fminnmp fmaxp fminp', ZPZZ, 0x64108000, OP, F)
E('fcadd', 'Z0.T, P10/m, Z0.T, Z5.T, @quarter16', 0x64008000, F); E('fcmla', f'Z0.T, P10/m, Z5.T, Z16.T, {rot}13', 0x64000000, F)
E('fcmla', f'Z0.h, Z5.h, Z16:3.h[{i2}], {rot}10', 0x64a01000); E('fcmla', f'Z0.s, Z5.s, Z16:4.s[{i1}], {rot}10', 0x64e01000)
def findexed(names, w, step=0x400):
    S(names, f'Z0.h, Z5.h, {xh}', w, step); S(names, f'Z0.s, Z5.s, {xs}', w + 0x800000, step); S(names, f'Z0.d, Z5.d, {xd}', w + 0xc00000, step)
findexed('fmla fmls', 0x64200000); findexed('fmul', 0x64202000); S('bfmla bfmls', f'Z0.h, Z5.h, {xh}', 0x64200800, 0x400); E('bfmul', f'Z0.h, Z5.h, {xh}', 0x64202800)
E('fclamp', ZZZ, 0x64202400, F); E('bfclamp', 'Z0.h, Z5.h, Z16.h', 0x64202400)
for n, w in (('fmlalb', 0x64a04000), ('fmlalt', 0x64a04400), ('fmlslb', 0x64a06000), ('fmlslt', 0x64a06400)):
    for b, z in (('', 0), ('b', 0x400000)): E(b + n, f'Z0.s, Z5.h, Z16:3.h[{h3}]', w + z); E(b + n, 'Z0.s, Z5.h, Z16.h', w + z + 0x4000)
E('bfdot', 'Z0.s, Z5.h, Z16.h', 0x64608000); E('bfdot', f'Z0.s, Z5.h, Z16:3.h[{i2}]', 0x64604000); E('fdot', 'Z0.s, Z5.h, Z16.h', 0x64208000); E('fdot', f'Z0.s, Z5.h, Z16:3.h[{i2}]', 0x64204000)
E('fdot', 'Z0.s, Z5.b, Z16.b', 0x64608400); E('fdot', 'Z0.h, Z5.b, Z16.b', 0x64208400); E('fdot', f'Z0.s, Z5.b, Z16:3.b[{i2}]', 0x64604400); E('fdot', f'Z0.h, Z5.b, Z16:3.b[{b3}]', 0x64204400)
E('fmlalb fmlalt', 'Z0.h, Z5.b, Z16.b', [0x64a08800, 0x64a09800]); S('fmlallbb fmlallbt fmlalltb fmlalltt', 'Z0.s, Z5.b, Z16.b', 0x64208800, 0x1000)
E('fmlalb fmlalt', f'Z0.h, Z5.b, Z16:3.b[{b4}]', [0x64205000, 0x64a05000]); E('fmlallbb fmlallbt fmlalltb fmlalltt', f'Z0.s, Z5.b, Z16:3.b[{b4}]', [0x6420c000, 0x6460c000, 0x64a0c000, 0x64e0c000])
E('fmmla', 'Z0.s, Z5.s, Z16.s', 0x64a0e400); E('fmmla', 'Z0.d, Z5.d, Z16.d', 0x64e0e400); E('bfmmla', 'Z0.s, Z5.h, Z16.h', 0x6460e400); E('fmmla', 'Z0.s, Z5.b, Z16.b', 0x6420e000); E('fmmla', 'Z0.h, Z5.b, Z16.b', 0x6460e000); E('fmmla', 'Z0.s, Z5.h, Z16.h', 0x6420e400); E('bfmmla', 'Z0.h, Z5.h, Z16.h', 0x64e0e000)
for k, n in enumerate(('f1cvt', 'f2cvt', 'bf1cvt', 'bf2cvt')): E(n, 'Z0.h, Z5.b', 0x65083000 + k * 0x400); E(n + 'lt', 'Z0.h, Z5.b', 0x65093000 + k * 0x400)
E('fcvtn', 'Z0.b, L6:4.h*2', 0x650a3000); E('fcvtnb', 'Z0.b, L6:4.s*2', 0x650a3400); E('bfcvtn', 'Z0.b, L6:4.h*2', 0x650a3800); E('fcvtnt', 'Z0.b, L6:4.s*2', 0x650a3c00)

# ---------------------------------------------------------------- memory
MULVL = "'mul 'vl"
s9 = I(-256, 255, (16, 6), (10, 3))
for n, w in (('ldr', 0x85800000), ('str', 0xe5800000)): E(n, f'P0, [XS5<, {s9}, {MULVL}>]', w); E(n, f'Z0, [XS5<, {s9}, {MULVL}>]', w + 0x4000)
def index(shift): return f", 'lsl #={shift}" if shift else ''
def plain(n, form, ss, si, shift, scale=1, name='mul'):
    """[x, x, lsl] and [x, #n, mul vl]; without a number the second."""
    if ss is not None: E(n, f'{form}, [XS5, XN16{index(shift)}]', ss)
    if si is not None: E(n, f'{form}, [XS5<, {I(-8 * scale, 7 * scale, (16, 4), scale=scale)}, {MULVL}>]', si)
LOADS = [('ld1b', 'b', 0), ('ld1b', 'h', 0), ('ld1b', 's', 0), ('ld1b', 'd', 0), ('ld1sw', 'd', 2), ('ld1h', 'h', 1), ('ld1h', 's', 1), ('ld1h', 'd', 1), ('ld1sh', 'd', 1), ('ld1sh', 's', 1), ('ld1w', 's', 2), ('ld1w', 'd', 2), ('ld1sb', 'd', 0), ('ld1sb', 's', 0), ('ld1sb', 'h', 0), ('ld1d', 'd', 3)]
for k, (n, s, sh) in enumerate(LOADS):
    k <<= 21
    plain(n, f'L0.{s}, P10/z', 0xa4004000 + k, 0xa400a000 + k, sh)
    E('ldff1' + n[3:], f'L0.{s}, P10/z, [XS5<, X16{index(sh)}>]', 0xa4006000 + k); plain('ldnf1' + n[3:], f'L0.{s}, P10/z', None, 0xa410a000 + k, sh)
    E('ld1r' + n[3:], f'L0.{s}, P10/z, [XS5<, {I(0, 63 << sh, (16, 6), scale=1 << sh)}>]', 0x84408000 + ((k >> 23) << 23) + ((k >> 21 & 3) << 13))
# Without an offset ldff1 has the register that is always 0.
T[:] = [(n, f, w | (31 << 16 if n.startswith('ldff1') and sum(1 for i in FORMS[f] if i[0] in ('x', 'xs')) == 1 else 0)) for n, f, w in T]
for k, s in enumerate(A):
    m = k << 23
    plain('ldnt1' + 'bhwd'[k], f'L0.{s}, P10/z', 0xa400c000 + m, 0xa400e000 + m, k); plain('stnt1' + 'bhwd'[k], f'L0.{s}, P10', 0xe4006000 + m, 0xe410e000 + m, k)
    for c in (2, 3, 4):
        plain(f'ld{c}' + 'bhwd'[k], f'L0.{s}*{c}, P10/z', 0xa400c000 + m + (c - 1 << 21), 0xa400e000 + m + (c - 1 << 21), k, c); plain(f'st{c}' + 'bhwd'[k], f'L0.{s}*{c}, P10', 0xe4006000 + m + (c - 1 << 21), 0xe410e000 + m + (c - 1 << 21), k, c)
    for n, w, sc in (('ld1rq', 0xa4000000, 16), ('ld1ro', 0xa4200000, 32)):
        E(n + 'bhwd'[k], f'L0.{s}, P10/z, [XS5, XN16{index(k)}]', w + m); E(n + 'bhwd'[k], f'L0.{s}, P10/z, [XS5<, {I(-8 * sc, 7 * sc, (16, 4), scale=sc)}>]', w + m + 0x2000)
    for j, z in enumerate(A):
        if j >= k: plain('st1' + 'bhwd'[k], f'L0.{z}, P10', 0xe4004000 + m + (j << 21), 0xe400e000 + m + (j << 21), k)
plain('ld1w', 'L0.q, P10/z', 0xa5008000, 0xa5102000, 2); plain('ld1d', 'L0.q, P10/z', 0xa5808000, 0xa5902000, 3); plain('st1w', 'L0.q, P10', 0xe5004000, 0xe500e000, 2); plain('st1d', 'L0.q, P10', 0xe5c04000, 0xe5c0e000, 3)
for c, a, b, d, e in ((2, 0xa4a08000, 0xa490e000, 0xe4600000, 0xe4400000), (3, 0xa5208000, 0xa510e000, 0xe4a00000, 0xe4800000), (4, 0xa5a08000, 0xa590e000, 0xe4e00000, 0xe4c00000)): plain(f'ld{c}q', f'L0.q*{c}, P10/z', a, b, 4, c); plain(f'st{c}q', f'L0.q*{c}, P10', d, e, 4, c)

# From addresses in a vector. U says without a sign, ff stops at the first fault.
for n, sh, u, sizes in (('sb', 0, 0, 'sd'), ('sh', 1, 0, 'sd'), ('sw', 2, 0, 'd'), ('b', 0, 1, 'sd'), ('h', 1, 1, 'sd'), ('w', 2, 1, 'sd'), ('d', 3, 1, 'd')):
    for ff in (0, 1):
        name = ('ldff1' if ff else 'ld1') + n
        w = (sh << 23) | (u << 14) | (ff << 13)
        im = I(0, 31 << sh, (16, 5), scale=1 << sh)
        if 's' in sizes:
            E(name, f'L0.s, P10/z, [XS5, Z16.s, @extend22]', 0x84000000 + w)
            if sh: E(name, f'L0.s, P10/z, [XS5, Z16.s, @extend22 #={sh}]', 0x84200000 + w)
            E(name, f'L0.s, P10/z, [Z5.s<, {im}>]', 0x84208000 + w)
        E(name, f'L0.d, P10/z, [XS5, Z16.d, @extend22]', 0xc4000000 + w)
        if sh: E(name, f'L0.d, P10/z, [XS5, Z16.d, @extend22 #={sh}]', 0xc4200000 + w); E(name, f"L0.d, P10/z, [XS5, Z16.d, 'lsl #={sh}]", 0xc4608000 + w)
        E(name, 'L0.d, P10/z, [XS5, Z16.d]', 0xc4408000 + w); E(name, f'L0.d, P10/z, [Z5.d<, {im}>]', 0xc4208000 + w)
    for t, s in enumerate('sd'):
        if s in sizes:
            for off, x in (('X16', 0), ('', 31 << 16)): E('ldnt1' + n, f'L0.{s}, P10/z, [Z5.{s}{", " + off if off else ""}]', (0xc4008000 + (u << 14) if t else 0x84008000 + (u << 13)) + (sh << 23) + x)
    if u:
        w = sh << 23; name = 'st1' + n
        if 's' in sizes:
            E(name, 'L0.s, P10, [XS5, Z16.s, @extend14]', 0xe4408000 + w)
            if sh: E(name, f'L0.s, P10, [XS5, Z16.s, @extend14 #={sh}]', 0xe4608000 + w)
            E(name, f'L0.s, P10, [Z5.s<, {im}>]', 0xe460a000 + w)
        E(name, 'L0.d, P10, [XS5, Z16.d, @extend14]', 0xe4008000 + w)
        if sh: E(name, f'L0.d, P10, [XS5, Z16.d, @extend14 #={sh}]', 0xe4208000 + w); E(name, f"L0.d, P10, [XS5, Z16.d, 'lsl #={sh}]", 0xe420a000 + w)
        E(name, 'L0.d, P10, [XS5, Z16.d]', 0xe400a000 + w); E(name, f'L0.d, P10, [Z5.d<, {im}>]', 0xe440a000 + w)
        for s, z in (('d', 0), ('s', 0x400000)):
            if s in sizes:
                for off, x in (('X16', 0), ('', 31 << 16)): E('stnt1' + n, f'L0.{s}, P10, [Z5.{s}{", " + off if off else ""}]', 0xe4002000 + z + w + x)
for off, x in (('X16', 0), ('', 31 << 16)): t = ', ' + off if off else ''; E('ld1q', f'L0.q, P10/z, [Z5.d{t}]', 0xc400a000 + x); E('st1q', f'L0.q, P10, [Z5.d{t}]', 0xe4202000 + x)
for k, s in enumerate('bhwd'):
    n = 'prf' + s
    E(n, f'@prefetch0, P10, [XS5, XN16{index(k)}]', 0x8400c000 + (k << 23)); E(n, f'@prefetch0, P10, [XS5<, {I(-32, 31, (16, 6))}, {MULVL}>]', 0x85c00000 + (k << 13))
    sh = f' #={k}' if k else ''
    E(n, f'@prefetch0, P10, [XS5, Z16.s, @extend22{sh}]', 0x84200000 + (k << 13)); E(n, f'@prefetch0, P10, [XS5, Z16.d, @extend22{sh}]', 0xc4200000 + (k << 13)); E(n, f'@prefetch0, P10, [XS5, Z16.d{index(k)}]', 0xc4608000 + (k << 13))
    for z, w in (('s', 0x8400e000), ('d', 0xc400e000)): E(n, f'@prefetch0, P10, [Z5.{z}<, {I(0, 31 << k, (16, 5), scale=1 << k)}>]', w + (k << 23))
# Two and four vectors, with a predicate that counts.
for k, s in enumerate(A):
    for c in (2, 4):
        w = (k << 13) | (0x8000 if c == 4 else 0); im = f'<, {I(-8 * c, 7 * c, (16, 4), scale=c)}, {MULVL}>'
        lst = 'L1:4' if c == 2 else 'L2:3'; far = 'M0'
        for n, base, q, nt in (('ld1', 0xa0000000, '/z', 0), ('ldnt1', 0xa0000000, '/z', 1), ('st1', 0xa0200000, '', 0), ('stnt1', 0xa0200000, '', 1)):
            for l, b, bit in ((lst, 0, 1), (far, 0x01000000, 8)):
                E(n + 'bhwd'[k], f'{l}.{s}*{c}, PN10:3{q}, [XS5, XN16{index(k)}]', base + w + b + nt * bit); E(n + 'bhwd'[k], f'{l}.{s}*{c}, PN10:3{q}, [XS5{im}]', base + 0x400000 + w + b + nt * bit)

# ---------------------------------------------------------------- SME: tiles, and the array they are parts of
TILE = 'P10/m, P13:3/m, Z5.{0}, Z16.{1}'
for n, d, s, w in (('fmop', 's', 's', 0x80800000), ('fmop', 'd', 'd', 0x80c00000), ('bfmop', 's', 'h', 0x81800000), ('fmop', 's', 'h', 0x81a00000), ('smop', 's', 'b', 0xa0800000), ('sumop', 's', 'b', 0xa0a00000), ('usmop', 's', 'b', 0xa1800000), ('umop', 's', 'b', 0xa1a00000),
                   ('smop', 'd', 'h', 0xa0c00000), ('sumop', 'd', 'h', 0xa0e00000), ('usmop', 'd', 'h', 0xa1c00000), ('umop', 'd', 'h', 0xa1e00000), ('smop', 's', 'h', 0xa0800008), ('umop', 's', 'h', 0xa1800008), ('fmop', 'h', 'h', 0x81800008), ('bfmop', 'h', 'h', 0x81a00008), ('bmop', 's', 's', 0x80800008)):
    for k, x in enumerate('as'): E(n + x, f'T0:{dict(h=1, s=2, d=3)[d]}.{d}, ' + TILE.format(s, s), w + k * 0x10)
E('fmopa', 'T0:1.h, ' + TILE.format('b', 'b'), 0x80a00008); E('fmopa', 'T0:2.s, ' + TILE.format('b', 'b'), 0x80a00000)
for n, w in (('addha', 0xc0900000), ('addva', 0xc0910000)): E(n, 'T0:2.s, P10/m, P13:3/m, Z5.s', w); E(n, 'T0:3.d, P10/m, P13:3/m, Z5.d', w + 0x400000)
def slices(at):
    # A slice of each size: the number of the tile above that of the row or column.
    for k, s in enumerate('bhsdq'):
        yield k, s, f'H{at + 4 - k}:{k}.{s}[U13:2, {I(0, (16 >> k) - 1, *([(at, 4 - k)] if k < 4 else []))}]'
for k, s, x in slices(5):
    for n in ('mova', 'mov'): E(n, f'Z0.{s}, P10/m, {x}', 0xc0020000 + (k << 22) if k < 4 else 0xc0c30000)
for k, s, x in slices(0):
    for n in ('mova', 'mov'): E(n, f'{x}, P10/m, Z5.{s}', 0xc0000000 + (k << 22) if k < 4 else 0xc0c10000)
    for n, q, w in (('ld1', '/z', 0xe0000000), ('st1', '', 0xe0200000)):
        w += k << 22 if k < 4 else 0x01c00000; n += 'bhwdq'[k]
        sh = f", 'lsl #={k}" if k else ''
        E(n, f'{{{x}}}, P10{q}, [XS5, X16{sh}]', w); E(n, f'{{{x}}}, P10{q}, [XS5]', w | 31 << 16)
o4 = I(0, 15, (0, 4))
for n, w in (('ldr', 0xe1000000), ('str', 0xe1200000)): E(n, f"'za[U13:2, {o4}], [XS5, {o4}, {MULVL}]", w); E(n, f"'za[U13:2, {I(0, 0)}], [XS5]", w); E(n, "'zt0, [XS5]", w + 0x1f8000)
E('zero', '{@tiles0}', 0xc0080000); E('zero', "{'zt0}", 0xc0480001)
E('movt', f"'zt0[{I(0, 56, (12, 3), scale=8)}], X0", 0xc04e03e0); E('movt', f"X0, 'zt0[{I(0, 56, (12, 3), scale=8)}]", 0xc04c03e0)
for n, w in (('smstart', 0xd503417f), ('smstop', 0xd503407f)): E(n, '', w + 0x600); E(n, "'sm", w + 0x200); E(n, "'za", w + 0x400)

# ---------------------------------------------------------------- without vectors
# Copying and filling memory: first, middle and last part, with 16 hints each.
HINTS = ['', 'wt', 'rt', 't', 'wn', 'wtwn', 'rtwn', 'twn', 'rn', 'wtrn', 'rtrn', 'trn', 'n', 'wtn', 'rtn', 'tn']
for k, x in enumerate('pme'):
    for h, y in enumerate(HINTS):
        for n, w in (('cpyf', 0x19000400), ('cpy', 0x1d000400)): E(n + x + y, '[XN0]!, [XN16]!, XN5!@distinct', w + (k << 22) + (h << 12))
    for h, y in enumerate(('', 't', 'n', 'tn')):
        w = (k * 4 + h) << 12
        E('set' + x + y, '[XN0]!, XN5!, X16@distinct', 0x19c00400 + w); E('setg' + x + y, '[XN0]!, XN5!, X16@distinct', 0x1dc00400 + w); E('setgo' + x + y, '[XN0]!, XN5!@distinct', 0x1ddf0000 + w)
ORDER = (('', 0), ('a', 0x800000), ('l', 0x400000), ('al', 0xc00000))
for o, z in ORDER:
    for n, w in (('rcwcas', 0x19200800), ('rcwscas', 0x59200800), ('rcwclr', 0x38209000), ('rcwset', 0x3820b000), ('rcwswp', 0x3820a000), ('rcwsclr', 0x78209000), ('rcwsset', 0x7820b000), ('rcwsswp', 0x7820a000)): E(n + o, 'X16, X0, [XS5]', w + z)
    for n, w in (('rcwclrp', 0x19209000), ('rcwsetp', 0x1920b000), ('rcwswpp', 0x1920a000), ('rcwsclrp', 0x59209000), ('rcwssetp', 0x5920b000), ('rcwsswpp', 0x5920a000), ('ldclrp', 0x19201000), ('ldsetp', 0x19203000), ('swpp', 0x19208000)): E(n + o, 'XN0, XN16, [XS5]', w + z)
    for n, w in (('rcwcasp', 0x19200c00), ('rcwscasp', 0x59200c00)): E(n + o, 'X16@pair16, @next16, X0@pair0, @next0, [XS5]', w + z)
    for n, w in (('ldtadd', 0x400), ('ldtclr', 0x1400), ('ldtset', 0x3400), ('swpt', 0x8400)):
        for r, v in (('W', 0x19200000), ('X', 0x59200000)): E(n + o, f'{r}16, {r}0, [XS5]', v + w + z)
    if 'a' not in o:
        for n, w in (('sttadd', 0x41f), ('sttclr', 0x141f), ('sttset', 0x341f)):
            for r, v in (('W', 0x19200000), ('X', 0x59200000)): E(n + o, f'{r}16, [XS5]', v + w + z)
    for t, w in (('h', 0x7c200000), ('s', 0xbc200000), ('d', 0xfc200000), ('b', 0x3c200000)):
        for n, x in (('add', 0), ('max', 0x4000), ('min', 0x5000), ('maxnm', 0x6000), ('minnm', 0x7000)):
            b, v = ('bf', 'h') if t == 'b' else ('f', t)
            E(f'ld{b}{n}{o}', f'V16.{v}, V0.{v}, [XS5]', w + x + z)
            if 'a' not in o: E(f'st{b}{n}{o}', f'V16.{v}, [XS5]', w + x + z + 0x801f)
# Atomics and exclusives with the rights of a program.
for o, z in (('', 0), ('a', 0x400000), ('l', 0x8000), ('al', 0x408000)): E(f'cas{o}t', 'X16, X0, [XS5]', 0xc9807c00 + z); E(f'casp{o}t', 'X16@pair16, @next16, X0@pair0, @next0, [XS5]', 0x49807c00 + z)
for r, w in (('W', 0x89000000), ('X', 0xc9000000)): E('ldtxr ldatxr', f'{r}0, [XS5]', [w + 0x5f7c00, w + 0x5ffc00]); E('sttxr stltxr', f'W16, {r}0, [XS5]', [w + 0x7c00, w + 0xfc00])
for v, u, sc in (('X{}', 0xe8000000, 8), ('V{}.q', 0xec000000, 16)):
    a, b = v.format(0), v.format(10); im = I(-64 * sc, 63 * sc, (15, 7), scale=sc)
    E('ldtp sttp', f'{a}, {b}, [XS5<, {im}>]', [u + 0x01400000, u + 0x01000000]); E('ldtp sttp', f'{a}, {b}, [XS5], {im}', [u + 0x00c00000, u + 0x00800000]); E('ldtp sttp', f'{a}, {b}, [XS5, {im}]!', [u + 0x01c00000, u + 0x01800000]); E('ldtnp sttnp', f'{a}, {b}, [XS5<, {im}>]', [u + 0x00400000, u])
# In order, with a step.
for r, w, n in (('W', 0x99000000, 4), ('X', 0xd9000000, 8)):
    E('ldiapp', f'{r}0, {r}16, [XS5]', w + 0x401800); E('ldiapp', f'{r}0, {r}16, [XS5], #={2 * n}', w + 0x400800); E('stilp', f'{r}0, {r}16, [XS5]', w + 0x1800); E('stilp', f'{r}0, {r}16, [XS5, {I(-2 * n, -2 * n)}]!', w + 0x800)
    E('ldapr', f'{r}0, [XS5], #={n}', w + 0xc00800 + 0); E('stlr', f'{r}0, [XS5, {I(-n, -n)}]!', w + 0x800800)
E('ldapp ldap stlp', 'X0, X16, [XS5]', [0xd9407800, 0xd9405800, 0xd9005800])
E('maddpt msubpt', 'X0, X5, X16, X10', [0x9b600000, 0x9b608000]); E('mlapt', 'Z0.d, Z5.d, Z16.d', 0x44c0d000); E('madpt', 'Z0.d, Z16.d, Z5.d', 0x44c0d800)
for n, w in (('paciasppc', 0xdac1a3fe), ('pacibsppc', 0xdac1a7fe), ('pacnbiasppc', 0xdac183fe), ('pacnbibsppc', 0xdac187fe), ('pacia171615', 0xdac18bfe), ('pacib171615', 0xdac18ffe), ('autia171615', 0xdac1bbfe), ('autib171615', 0xdac1bffe), ('pacm', 0xd50324ff)): E(n, '', w)
for n, w in (('autiasppcr', 0xdac1901e), ('autibsppcr', 0xdac1941e)): E(n, 'X5', w)
# Compare and jump.
for k, n in ((0, 'gt'), (1, 'ge'), (2, 'hi'), (3, 'hs'), (6, 'eq'), (7, 'ne')):
    back = {'gt': 'lt', 'ge': 'le', 'hi': 'lo', 'hs': 'ls'}.get(n)
    for z, r, w in (('', 'W', 0x74000000), ('', 'X', 0xf4000000), ('b', 'W', 0x74008000), ('h', 'W', 0x7400c000)):
        E(f'cb{z}{n}', f'{r}0, {r}16, @label5', w + (k << 21))
        if back: E(f'cb{z}{back}', f'{r}16, {r}0, @label5', w + (k << 21))
for k, n, d in ((0, 'gt', 0), (1, 'lt', 0), (2, 'hi', 0), (3, 'lo', 0), (6, 'eq', 0), (7, 'ne', 0), (0, 'ge', -1), (1, 'le', 1), (2, 'hs', -1), (3, 'ls', 1)):
    for r, w in (('W', 0x75000000), ('X', 0xf5000000)): E('cb' + n, f'{r}0, {I(-d, 63 - d, (15, 6), bias=d)}, @label5', w + (k << 21))
for n, w in (('ldap1', 0x0d418400), ('stl1', 0x0d018400)): E(n, f"{{@lane0}}[{I(0, 1, (30, 1))}], [XS5]", w)
E('stcph', '', 0xd503269f); E('stshh', "'keep", 0xd503261f); E('stshh', "'strm", 0xd503263f)
E('brb', "'iall", 0xd509729f); E('brb', "'inj", 0xd50972bf); E('dfb', '', 0xd5033c9f)
E('retaasppcr retabsppcr', 'X0', [0xd65f0be0, 0xd65f0fe0])

if __name__ == '__main__':
    T.sort(key=lambda t: t[0])
    kinds = ('z p pn x w r xs xn rs v neon list far_list p_list imm is sign word size copy even next distinct right left element pattern prefetch extend mask unmask signed unsigned '
             'float zero half two one turn quarter select tile slice tiles label lane').split()
    # Whether a register or number stands there twice, the reader sees by itself.
    FORMS[:] = [tuple((k.replace('_same', ''), *x) for k, *x in f) for f in FORMS]
    assert {i[0] for f in FORMS for i in f} == set(kinds), {i[0] for f in FORMS for i in f} ^ set(kinds)
    out = '''//! SVE, SVE2 and SME of ARM64.
//!
//! Made by tools/gen_arm64_sve_table.py, which holds them as the manual writes them. Change the script,
//! not this file.

/// One part of the assembly of an instruction; arm64_sve.sig says what each is.
pub const Kind = enum(u8) {
'''
    for k in kinds: out += f'    {k},\n'
    out += '''};
pub const Item = struct { Kind, u8, u8, u8 };
pub const Row = struct { name: []const u8, form: u16, word: u32 };
/// A number from `low` to `high`: divided by `scale`, `bias` added (or taken from `bias` when `minus`), and
/// its bits put to `parts`, each where and how many, the highest first.
pub const Number = struct { low: i16, high: i16, scale: u8, bias: i8, minus: bool, parts: []const [2]u5 };

pub const words = [_][]const u8{ ''' + ', '.join(f'"{w}"' for w in WORDS) + ''' };

pub const numbers = [_]Number{
'''
    for low, high, scale, bias, minus, parts in IMMS:
        p = ', '.join(f'.{{ {a}, {b} }}' for a, b in parts)
        out += f'    .{{ .low = {low}, .high = {high}, .scale = {scale}, .bias = {bias}, .minus = {"true" if minus else "false"}, .parts = &.{{ {p} }} }},\n'
    out += '};\n\npub const forms = [_][]const Item{\n'
    def lit(i):
        k, a, s, g = i
        c = f"'{chr(g)}'" if k == 'sign' else str(g)
        return f".{{ .{k}, {a}, {repr(s) if s != '-' else 0}, {c} }}"
    for f in FORMS: out += '    &.{' + (' ' + ', '.join(map(lit, f)) + ' ' if f else '') + '},\n'
    out += '};\n\n/// Sorted by name; those of one name are tried in this order.\npub const rows = [_]Row{\n'
    for n, f, w in T: out += f'    .{{ .name = "{n}", .form = {f}, .word = 0x{w:08x} }},\n'
    open(sys.argv[1], 'w', newline='\n').write(out + '};\n')
    print(len(T), 'rows', len(FORMS), 'forms', len(IMMS), 'numbers', len({t[0] for t in T}), 'names')
