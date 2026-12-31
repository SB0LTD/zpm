#!/usr/bin/env python3
"""Writes src/assembler/arm_table.sig: MVE and the other instructions of ARMv8.1-M, those of ARMv8-A that
came after its first version, and what else arm.sig and arm_simd.sig lack, as the manuals have them.

    python tools/gen_arm_table.py src/assembler/arm_table.sig

The type belongs to the name. An operand is a letter and its place, some with a second number, in the order of
the assembly; the rows of a name are tried one after another:
    q13          q0 to q7 at 13 (MVE);  D1 Q2 S3  registers of NEON and VFP, first, second or third
    r16 z16      a general register without pc; one without sp, where 15 is zr;  o0  any
    e17.3 h9.3   an even register, and the odd one with it: half of it, 3 bits;  U  z at 16 and 0
    uA.N         N bits at A;  =90  that number;  bA.N  a number less one;  *A.N  1 to 32, 32 as 0
    }S.M         a shift to the right by 1 to M: (S - v) at 16;  {16.M  to the left by 0 to M - 1 at 16
    ]            1 to 32 as imm3 at 12 and imm2 at 6;  K  16 bits at 8 and at 0;  V  8 bits of a float at 16 and 0
    k            1, 2, 4 or 8 at 7 and 0;  w  #48 or #64;  R  #0 #90 #180 #270 at 12 and 0;  T t  the same at 23, at 20
    c4 C4        a condition, and its opposite;  Y y W j  that of vcmp and vpt: of i, s, u and f
    xN           [n] behind the register that stands last, see `lane`;  &  #0;  #  zr at 0
    l            lr;  B  a label ahead;  J  one behind, both for loops
    aN AN        [r0{, #n}]{!} with 7 bits in units of 2^N; the second needs r0 to r7;  H  [r0{, #n}], 8 bits of halves
    vN           [q0{, #n}]{!};  iN  [r0, q1{, uxtw #N}];  p  [r0]{!};  P  [r0]
    L2 L4        {q0, q1}, {q0-q3} at 13;  G  {r0-r3, lr, apsr};  F  {s0-s3, vpr} or {d0-d3, vpr}
    N M ~        the first operand is another register than that at 17, at 1, than the second
    !            there may be a !, at 21;  '...  words
Sets: T Thumb, A A32; c: it may have a condition.
"""
import sys

ROWS = []


def E(names, form, t=None, a=None, c=0):
    """`t` and `a` are the words for Thumb and for A32."""
    for n in names.split():
        if t is not None and t == a: ROWS.append((n, form, t, 3 | c * 4))
        else:
            if t is not None: ROWS.append((n, form, t, 1 | c * 4))
            if a is not None: ROWS.append((n, form, a, 2 | c * 4))
def same(names, form, w, c=0): E(names, form, w, w, c)
def neon(names, form, w):
    """As A32 has it."""
    E(names, form, {0xf2: 0xef, 0xf3: 0xff}[w >> 24] << 24 | w & 0xffffff, w)
def mve(name, form, w): E(name, form, w)
SZ = ('8', '16', '32')
U = 1 << 28

# ---------------------------------------------------------------- MVE: with a general register, long, narrow
for k, z in enumerate(SZ):
    s = k << 20
    QQR = 'q13q17r0'
    for n, w in (('vadd', 0xee010f40), ('vsub', 0xee011f40), ('vmul', 0xee011e60), ('vmla', 0xee010e40), ('vmlas', 0xee011e40)):
        for t in ('i', 's', 'u'): mve(f'{n}.{t}{z}', QQR, w | s)
    for n, w in (('vqadd', 0xee000f60), ('vqsub', 0xee001f60), ('vhadd', 0xee000f40), ('vhsub', 0xee001f40)): mve(f'{n}.s{z}', QQR, w | s); mve(f'{n}.u{z}', QQR, w | s | U)
    for n, w in (('vqdmulh', 0xee010e60), ('vqrdmulh', 0xfe010e60), ('vqdmlah', 0xee000e60), ('vqrdmlah', 0xee000e40), ('vqdmlash', 0xee001e60), ('vqrdmlash', 0xee001e40)): mve(f'{n}.s{z}', QQR, w | s)
    mve('vbrsr.' + z, QQR, 0xfe011e60 | s)
    for n, w in (('vshl', 0xee311e60), ('vqshl', 0xee311ee0), ('vrshl', 0xee331e60), ('vqrshl', 0xee331ee0)):
        mve(f'{n}.s{z}', 'q13r0', w | k << 18); mve(f'{n}.u{z}', 'q13r0', w | k << 18 | U)
    QQQ = 'q13q17q1'
    for r, b in ((90, 0), (270, 1)): mve('vcadd.i' + z, QQQ + f'={r}', 0xfe000f00 | s | b << 12); mve('vhcadd.s' + z, QQQ + f'={r}', 0xee000f00 | s | b << 12)
    for t, b in (('b', 0), ('t', 0x1000)):
        for g, u in (('s', 0), ('u', U)): mve(f'vmull{t}.{g}{z}', QQQ, 0xee010e00 | s | b | u)
    for n, w in (('vqdmladh', 0xee000e00), ('vqdmladhx', 0xee001e00), ('vqrdmladh', 0xee000e01), ('vqrdmladhx', 0xee001e01), ('vqdmlsdh', 0xfe000e00), ('vqdmlsdhx', 0xfe001e00), ('vqrdmlsdh', 0xfe000e01), ('vqrdmlsdhx', 0xfe001e01)): mve(f'{n}.s{z}', QQQ, w | s)
    for n, w in (('vmulh', 0xee010e01), ('vrmulh', 0xee011e01)): mve(f'{n}.s{z}', QQQ, w | s); mve(f'{n}.u{z}', QQQ, w | s | U)
    mve('vmaxa.s' + z, 'q13q1', 0xee330e81 | k << 18); mve('vmina.s' + z, 'q13q1', 0xee331e81 | k << 18)
    for g, u in (('s', 0), ('u', U)):
        mve(f'vaddv.{g}{z}', 'e13.3q1', 0xeef10f00 | k << 18 | u); mve(f'vaddva.{g}{z}', 'e13.3q1', 0xeef10f20 | k << 18 | u)
        mve(f'vmaxv.{g}{z}', 'r12q1', 0xeee20f00 | k << 18 | u); mve(f'vminv.{g}{z}', 'r12q1', 0xeee20f80 | k << 18 | u); mve(f'vabav.{g}{z}', 'r12q17q1', 0xee800f01 | s | u)
        for n, w, x in (('vidup', 0xee010f6e, 0), ('vddup', 0xee011f6e, 0), ('viwdup', 0xee010f60, 1), ('vdwdup', 0xee011f60, 1)):
            if u: mve(f'{n}.u{z}', 'q13e17.3' + ('h1.3' if x else '') + 'k', w | s)
    mve('vmaxav.s' + z, 'r12q1', 0xeee00f00 | k << 18); mve('vminav.s' + z, 'r12q1', 0xeee00f80 | k << 18)
    E(f'vctp.{z}', 'r16', 0xf000e801 | s); E(f'dlstp.{z}', 'lr16', 0xf000e001 | s); E(f'wlstp.{z}', 'lr16B', 0xf000c001 | s)
E('vctp.64', 'r16', 0xf030e801); E('dlstp.64', 'lr16', 0xf030e001); E('wlstp.64', 'lr16B', 0xf030c001)
for z, s in (('16', U), ('32', 0)):
    for n, w in (('vadd', 0xee300f40), ('vsub', 0xee301f40), ('vmul', 0xee310e60), ('vfma', 0xee310e40), ('vfmas', 0xee311e40)): mve(f'{n}.f{z}', 'q13q17r0', w | s)
    f = 1 << 20 if z == '32' else 0
    for d in 'QD':
        q = 0x40 if d == 'Q' else 0
        for r, b in ((90, 0), (270, 1)): same(f'vcadd.f{z}', f'{d}1{d}2{d}3={r}', 0xfc800800 | f | b << 24 | q)
        same(f'vcmla.f{z}', f'{d}1{d}2{d}3T', 0xfc200800 | f | q)
        same(f'vcmla.f{z}', f'{d}1{d}2D3x{1 if z == "16" else 0}t', 0xfe000800 | (f << 3) | q)
    mve(f'vcmul.f{z}', 'q13q17q1R', 0xee300e00 | (U if z == '32' else 0))
    mve('vmaxnma.f' + z, 'q13q1', 0xee3f0e81 | s); mve('vminnma.f' + z, 'q13q1', 0xee3f1e81 | s)
    for n, w in (('vmaxnmv', 0xeeee0f00), ('vminnmv', 0xeeee0f80), ('vmaxnmav', 0xeeec0f00), ('vminnmav', 0xeeec0f80)): mve(f'{n}.f{z}', 'r12q1', w | s)
    for t, b in (('b', 0), ('t', 0x1000)):
        h = 0x10000000 if z == '32' else 0
        mve(f'vqdmull{t}.s{z}', 'q13q17q1', 0xee300f01 | b | h); mve(f'vqdmull{t}.s{z}', 'q13q17r0', 0xee300f60 | b | h)
        mve(f'vmull{t}.p{"8" if z == "16" else "16"}', 'q13q17q1', 0xee310e00 | b | h)
        k = 0 if z == '16' else 1
        for g, u in (('s', 0), ('u', U)):
            mve(f'vmovl{t}.{g}{8 << k}', 'q13q1', (0xeea80f40 if not k else 0xeeb00f40) | b | u); mve(f'vqmovn{t}.{g}{z}', 'q13q1', 0xee330e01 | k << 18 | b | u)
            mve(f'vshll{t}.{g}{8 << k}', f'q13q1={8 << k}', 0xee310e01 | k << 18 | b | u); mve(f'vshll{t}.{g}{8 << k}', f'q13q1{{16.{8 << k}', (0xeea80f40 if not k else 0xeeb00f40) | b | u)
            mve(f'vqshrn{t}.{g}{z}', f'q13q1}}{16 << k}.{8 << k}', 0xee800f40 | b | u); mve(f'vqrshrn{t}.{g}{z}', f'q13q1}}{16 << k}.{8 << k}', 0xee800f41 | b | u)
        mve(f'vmovn{t}.i{z}', 'q13q1', 0xfe310e81 | k << 18 | b); mve(f'vqmovun{t}.s{z}', 'q13q1', 0xee310e81 | k << 18 | b)
        for n, g, w in (('vshrn', 'i', 0xee800fc1), ('vrshrn', 'i', 0xfe800fc1), ('vqshrun', 's', 0xee800fc0), ('vqrshrun', 's', 0xfe800fc0)): mve(f'{n}{t}.{g}{z}', f'q13q1}}{16 << k}.{8 << k}', w | b)
for n, w in (('vadc', 0xee300f00), ('vadci', 0xee301f00), ('vsbc', 0xfe300f00), ('vsbci', 0xfe301f00)): mve(n + '.i32', 'q13q17q1', w)
for t, b in (('b', 0), ('t', 0x1000)): mve(f'vcvt{t}.f16.f32', 'q13q1', 0xee3f0e01 | b); mve(f'vcvt{t}.f32.f16', 'q13q1', 0xfe3f0e01 | b)
mve('vshlc', 'q13r0*16.5', 0xeea00fc0)
# Comparisons; `vpt` is the same with a mask.
for g, z, w in ([('i', z, 0xfe010f00 | k << 20) for k, z in enumerate(SZ)] + [('s', z, 0xfe010f00 | k << 20) for k, z in enumerate(SZ)] + [('u', z, 0xfe010f00 | k << 20) for k, z in enumerate(SZ)] + [('f', '32', 0xee310f00), ('f', '16', 0xfe310f00)]):
    mve(f'vcmp.{g}{z}', {'i': 'Y', 's': 'y', 'u': 'W', 'f': 'j'}[g] + 'q17q1', w); mve(f'vcmp.{g}{z}', {'i': 'Y', 's': 'y', 'u': 'W', 'f': 'j'}[g] + 'q17#0', w | 0x40)
mve('vpsel', 'q13q17q1', 0xfe310f01); mve('vpnot', '', 0xfe310f4d)
# Sums over a vector.
for z, w in (('8', 0xeef00f00), ('16', 0xeef00e00), ('32', 0xeef10e00)):
    for a, b in (('', 0), ('a', 0x20)):
        for g, u in (('s', 0), ('u', U)):
            mve(f'vmladav{a}.{g}{z}', 'e13.3q17q1', w | b | u); mve(f'vmlav{a}.{g}{z}', 'e13.3q17q1', w | b | u)
        mve(f'vmladav{a}x.s{z}', 'e13.3q17q1', w | b | 0x1000)
        d = 0xfef00e01 if z == '8' else w | 1
        for x, y in (('', 0), ('x', 0x1000)): mve(f'vmlsdav{a}{x}.s{z}', 'e13.3q17q1', d | b | y)
LH = 'e13.3h20.3'
for a, b in (('', 0), ('a', 0x20)):
    for z, w in (('16', 0xee800e00), ('32', 0xee810e00)):
        for g, u in (('s', 0), ('u', U)): mve(f'vmlaldav{a}.{g}{z} vmlalv{a}.{g}{z}', LH + 'q17q1', w | b | u)
        mve(f'vmlaldav{a}x.s{z}', LH + 'q17q1', w | b | 0x1000)
        for x, y in (('', 0), ('x', 0x1000)): mve(f'vmlsldav{a}{x}.s{z}', LH + 'q17q1', w | b | y | 1)
    for g, u in (('s', 0), ('u', U)): mve(f'vrmlaldavh{a}.{g}32 vrmlalvh{a}.{g}32', LH + 'q17q1', 0xee800f00 | b | u); mve(f'vaddlv{a}.{g}32', LH + 'q1', 0xee890f00 | b | u)
    mve(f'vrmlaldavh{a}x.s32', LH + 'q17q1', 0xee801f00 | b)
    for x, y in (('', 0), ('x', 0x1000)): mve(f'vrmlsldavh{a}{x}.s32', LH + 'q17q1', 0xfe800e01 | b | y)
mve('vmov', 'r0r16q13x2q13x3', 0xec000f00); mve('vmov', 'q13x2q13x3r0r16', 0xec100f00)

# ---------------------------------------------------------------- MVE: memory
for op, L in (('vldr', 1 << 20), ('vstr', 0)):
    for k, s in enumerate('bhw'):
        full = str(8 << k)
        for g in ('.', '.u', '.s', '.f', '.i')[:4 if L else 5]:
            if g == '.f' and not k: continue
            mve(f'{op}{s}{g}{full}', f'q13a{k}', 0xec001e00 | L | k << 7)
    def types(z, sign):
        # A store has no sign.
        return ([('.s', 0), ('.u', U)] if L else [('.', 0), ('.s', 0), ('.u', 0), ('.i', 0)])
    for s, k, z in (('b', 0, 1), ('b', 0, 2), ('h', 1, 2)):
        for g, u in types(z, L): mve(f'{op}{s}{g}{8 << z}', f'q13A{k}', 0xec000e00 | L | u | k << 19 | z << 7)
    for s, k, m in (('b', 0, 0), ('h', 1, 0x10), ('w', 2, 0x40), ('d', 3, 0x50)):
        for z in range(k, 4 if k == 3 else 3):
            for g in ('.u', '.s', '.', '.f', '.i')[:4 if L else 5]:
                if L and z != k and g not in ('.u', '.s') or (g == '.f' and (z != k or not k)): continue
                u = U if L and not (g == '.s' and z != k) else 0
                mve(f'{op}{s}{g}{8 << z}', f'q13i{k}', 0xec800e00 | L | u | z << 7 | m)
        if k > 1:
            for g in ('.u', '.s', '.', '.f', '.i')[:4 if L else 5]: mve(f'{op}{s}{g}{8 << k}', f'q13v{k}', 0xfd001e00 | L | (k - 2) << 8)
    for c in (2, 4):
        for i in range(c):
            for k, z in enumerate(SZ): mve(f'{"vld" if L else "vst"}{c}{i}.{z}', f'L{c}p', 0xfc801e00 | L | k << 7 | i << 5 | (c == 4))

# ---------------------------------------------------------------- ARMv8.1-M: loops, choices, long shifts, security
E('dls', 'lr16', 0xf040e001); E('wls', 'lr16B', 0xf040c001); E('le', 'lJ', 0xf00fc001); E('le', 'J', 0xf02fc001); E('letp', 'lJ', 0xf01fc001); E('lctp', '', 0xf00fe001, c=1)
for n, w, up in (('csel', 0x8000, 0), ('csinc', 0x9000, 'cinc'), ('csinv', 0xa000, 'cinv'), ('csneg', 0xb000, 'cneg')):
    E(n, 'z8z16z0c4', 0xea500000 | w)
    if up: E(up, 'z8UC4', 0xea500000 | w)
E('cset', 'z8C4', 0xea5f900f); E('csetm', 'z8C4', 0xea5fa00f)
for n, w, k in (('lsll', 0xea50010f, 0), ('asrl', 0xea50012f, 0), ('lsrl', 0xea50011f, 0), ('sqshll', 0xea51013f, 0), ('srshrl', 0xea51012f, 0), ('uqshll', 0xea51010f, 0), ('urshrl', 0xea51011f, 0)): E(n, 'e17.3h9.3]', w)
E('lsll', 'e17.3h9.3r12', 0xea50010d); E('asrl', 'e17.3h9.3r12', 0xea50012d); E('uqrshll', 'e17.3h9.3wr12', 0xea51010d); E('sqrshrl', 'e17.3h9.3wr12', 0xea51012d)
E('sqrshr', 'r16r12~', 0xea500f2d); E('uqrshl', 'r16r12~', 0xea500f0d)
for n, w in (('sqshl', 0xea500f3f), ('srshr', 0xea500f2f), ('uqshl', 0xea500f0f), ('urshr', 0xea500f1f)): E(n, 'r16]', w)
E('clrm', 'G', 0xe89f0000, c=1); E('vscclrm', 'F', 0xec9f0a00, c=1); E('vlstm', 'r16', 0xec200a00, c=1); E('vlldm', 'r16', 0xec300a00, c=1)
R12 = "'r12'lr'sp"
E('pacbti', R12, 0xf3af800d); E('pac', R12, 0xf3af801d); E('aut', R12, 0xf3af802d); E('bti', '', 0xf3af800f)
E('pacg', 'r8r16o0', 0xfb60f000); E('autg', 'r12r16o0', 0xfb500f00); E('bxaut', 'r12r16o0', 0xfb500f10)
E('sg', '', 0xe97fe97f); E('bxns', 'n3.4', 0x4704, c=1); E('blxns', 'r3', 0x4784, c=1)
for n, w in (('tt', 0), ('ttt', 0x40), ('tta', 0x80), ('ttat', 0xc0)): E(n, 'r8r16', 0xe840f000 | w, c=1)

# ---------------------------------------------------------------- ARMv8-A and the system
for k, s in enumerate('bhw'):
    for c, t, a in (('', 0xfac0f080, 0xe1000040), ('c', 0xfad0f080, 0xe1000240)): E(f'crc32{c}{s}', 'r8r16r0', t | k << 4); E(f'crc32{c}{s}', 'r12r16r0', None, a | k << 21)
E('dbg', 'u0.4', 0xf3af80f0, 0xe320f0f0, 1); E('esb', '', 0xf3af8010, 0xe320f010, 1); E('clrbhb', '', 0xf3af8016, 0xe320f016); E('tsb', "'csync", 0xf3af8012, 0xe320f012)
for k in (1, 2, 3): E(f'dcps{k}', '', 0xf78f8000 | k)
E('eret', '', 0xf3de8f00, 0xe160006e, 1); E('hlt', 'u0.6', 0xba80); E('hlt', 'K', None, 0xe1000070); E('setpan', 'u3.1', 0xb610); E('setpan', 'u9.1', None, 0xf1100000)
E('ssbb', '', 0xf3bf8f40, 0xf57ff040); E('pssbb', '', 0xf3bf8f44, 0xf57ff044); E('dfb', '', 0xf3bf8f4c, 0xf57ff04c); E('trap', '', 0xdefe, 0xe7ffdefe)
for n, t, pu in (('da', None, 0), ('ia', 0xe98dc000, 1), ('db', 0xe80dc000, 2), ('ib', None, 3)):
    a = 0xf84d0500 | (pu & 1) << 23 | (pu >> 1) << 24
    E('srs' + n, "'spu0.5", t, a); E('srs' + n, "'sp!u0.5", None if t is None else t | 1 << 21, a | 1 << 21)
    E('rfe' + n, 'r16!', {1: 0xe990c000, 2: 0xe810c000}.get(pu), 0xf8100a00 | (pu & 1) << 23 | (pu >> 1) << 24)
E('srs', "'spu0.5", 0xe98dc000, 0xf8cd0500); E('srs', "'sp!u0.5", 0xe9adc000, 0xf8ed0500); E('rfe', 'r16!', 0xe990c000, 0xf8900a00)
E('ssat16', 'r8b0.4r16', 0xf3200000, None, 1); E('ssat16', 'r12b16.4r0', None, 0xe6a00f30, 1); E('usat16', 'r8u0.4r16', 0xf3a00000, None, 1); E('usat16', 'r12u16.4r0', None, 0xe6e00f30, 1)
# VFP: half floats, choices, roundings.
for t, b in (('b', 0), ('t', 0x80)):
    same(f'vcvt{t}.f32.f16', 'S1S3', 0xeeb20a40 | b, 1); same(f'vcvt{t}.f16.f32', 'S1S3', 0xeeb30a40 | b, 1); same(f'vcvt{t}.f64.f16', 'D1S3', 0xeeb20b40 | b, 1); same(f'vcvt{t}.f16.f64', 'S1D3', 0xeeb30b40 | b, 1); same(f'vcvt{t}.bf16.f32', 'S1S3', 0xeeb30940 | b, 1)
for k, c in enumerate(('eq', 'vs', 'ge', 'gt')):
    for f, r, w in (('f16', 'S', 0x900), ('f32', 'S', 0xa00), ('f64', 'D', 0xb00)): same(f'vsel{c}.{f}', f'{r}1{r}2{r}3', 0xfe000000 | k << 20 | w)
same('vjcvt.s32.f64', 'S1D3', 0xeeb90bc0, 1); same('vmovx.f16', 'S1S3', 0xfeb00a40); same('vins.f16', 'S1S3', 0xfeb00ac0)
F16 = 0x900
for n, w in (('vadd', 0xee300000), ('vsub', 0xee300040), ('vmul', 0xee200000), ('vnmul', 0xee200040), ('vdiv', 0xee800000), ('vmla', 0xee000000), ('vmls', 0xee000040), ('vnmla', 0xee100040), ('vnmls', 0xee100000), ('vfma', 0xeea00000), ('vfms', 0xeea00040), ('vfnma', 0xee900040), ('vfnms', 0xee900000)): same(n + '.f16', 'S1S2S3', w | F16, 1)
for n, w in (('vabs', 0xeeb000c0), ('vneg', 0xeeb10040), ('vsqrt', 0xeeb100c0), ('vcmp', 0xeeb40040), ('vcmpe', 0xeeb400c0), ('vrintr', 0xeeb60040), ('vrintz', 0xeeb600c0), ('vrintx', 0xeeb70040)): same(n + '.f16', 'S1S3', w | F16, 1)
same('vcmp.f16', 'S1&', 0xeeb50940, 1); same('vcmpe.f16', 'S1&', 0xeeb509c0, 1); same('vrintr.f32', 'S1S3', 0xeeb60a40, 1); same('vrintr.f64', 'D1D3', 0xeeb60b40, 1)
for k, c in enumerate('anpm'):
    same(f'vrint{c}.f16', 'S1S3', 0xfeb80940 | k << 16)
    for f, r, w in (('f16', 'S', 0x900), ('f32', 'S', 0xa00), ('f64', 'D', 0xb00)):
        if f == 'f16': same(f'vcvt{c}.s32.{f}', f'S1{r}3', 0xfebc00c0 | k << 16 | w); same(f'vcvt{c}.u32.{f}', f'S1{r}3', 0xfebc0040 | k << 16 | w)
for n, w in (('vmaxnm', 0xfe800000), ('vminnm', 0xfe800040)): same(n + '.f16', 'S1S2S3', w | F16)
same('vcvt.f16.s32', 'S1S3', 0xeeb809c0, 1); same('vcvt.f16.u32', 'S1S3', 0xeeb80940, 1); same('vcvt.s32.f16', 'S1S3', 0xeebd09c0, 1); same('vcvt.u32.f16', 'S1S3', 0xeebc09c0, 1); same('vcvtr.s32.f16', 'S1S3', 0xeebd0940, 1); same('vcvtr.u32.f16', 'S1S3', 0xeebc0940, 1)
same('vmov.f16', 'S1V', 0xeeb00900, 1); same('vmov.f16', 'S2r12', 0xee000910, 1); same('vmov.f16', 'r12S2', 0xee100910, 1)
for n, w in (('vldr', 0xed100900), ('vstr', 0xed000900)): same(n + '.16', 'S1H', w, 1)

# ---------------------------------------------------------------- NEON of ARMv8.1 to v8.6; .f16 of the older ones
for d in 'DQ':
    q = 0x40 if d == 'Q' else 0
    DDD, DD = f'{d}1{d}2{d}3', f'{d}1{d}3'
    for n, w in (('vsdot.s8', 0xfc200d00), ('vudot.u8', 0xfc200d10), ('vdot.bf16', 0xfc000d00), ('vusdot.s8', 0xfca00d00)):
        same(n, DDD, w | q)
        if n != 'vusdot.s8': same(n, f'{d}1{d}2D3x4', (w & 0xffffff | 0xfe000000) | q)
    same('vusdot.s8', f'{d}1{d}2D3x4', 0xfe800d00 | q); same('vsudot.u8', f'{d}1{d}2D3x4', 0xfe800d10 | q)
    h, r = ('D', 0x40) if d == 'Q' else ('S', 0)
    for n, w in (('vfmal', 0), ('vfmsl', 1)):
        same(n + '.f16', f'{d}1{h}2{h}3', 0xfc200810 | w << 23 | r)
        same(n + '.f16', f'{d}1{h}2{h}3x{5 if r else 6}', 0xfe000810 | w << 20 | r)
    for k, z in ((1, 's16'), (2, 's32')):
        for n, w in (('vqrdmlah', 0xf3000b10), ('vqrdmlsh', 0xf3000c10)): neon(f'{n}.{z}', DDD, w | k << 20 | q)
        for n, w in (('vqrdmlah', 0xf2800e40), ('vqrdmlsh', 0xf2800f40)): neon(f'{n}.{z}', f'{d}1{d}2D3x{6 + k}', w | k << 20 | (q and 1 << 24))
    H = 1 << 20
    for n, w in (('vadd', 0xf2000d00), ('vsub', 0xf2200d00), ('vabd', 0xf3200d00), ('vmul', 0xf3000d10), ('vmla', 0xf2000d10), ('vmls', 0xf2200d10), ('vfma', 0xf2000c10), ('vfms', 0xf2200c10), ('vceq', 0xf2000e00), ('vcge', 0xf3000e00), ('vcgt', 0xf3200e00), ('vacge', 0xf3000e10), ('vacgt', 0xf3200e10),
                 ('vmax', 0xf2000f00), ('vmin', 0xf2200f00), ('vmaxnm', 0xf3000f10), ('vminnm', 0xf3200f10), ('vrecps', 0xf2000f10), ('vrsqrts', 0xf2200f10)): neon(n + '.f16', DDD, w | H | q)
    if d == 'D':
        for n, w in (('vpadd', 0xf3000d00), ('vpmax', 0xf3000f00), ('vpmin', 0xf3200f00)): neon(n + '.f16', DDD, w | H)
    for n, w in (('vmla', 0xf2900140), ('vmls', 0xf2900540), ('vmul', 0xf2900940)): neon(n + '.f16', f'{d}1{d}2D3x7', w | (q and 1 << 24))
    for n, w in (('vabs', 0xf3b50700), ('vneg', 0xf3b50780), ('vrecpe', 0xf3b70500), ('vrsqrte', 0xf3b70580), ('vrintn', 0xf3b60400), ('vrintx', 0xf3b60480), ('vrinta', 0xf3b60500), ('vrintz', 0xf3b60580), ('vrintm', 0xf3b60680), ('vrintp', 0xf3b60780),
                 ('vcvt.f16.s16', 0xf3b70600), ('vcvt.f16.u16', 0xf3b70680), ('vcvt.s16.f16', 0xf3b70700), ('vcvt.u16.f16', 0xf3b70780)): neon(n if '.' in n else n + '.f16', DD, w | q)
    for k, c in enumerate('anpm'): neon(f'vcvt{c}.s16.f16', DD, 0xf3b70000 | k << 8 | q); neon(f'vcvt{c}.u16.f16', DD, 0xf3b70080 | k << 8 | q)
    for n, w in (('vceq', 0xf3b50500), ('vcge', 0xf3b50480), ('vcgt', 0xf3b50400), ('vcle', 0xf3b50580), ('vclt', 0xf3b50600)): neon(n + '.f16', DD + '&', w | q)
    for n, w in (('vcvt.f16.s16', 0xf2800c10), ('vcvt.f16.u16', 0xf3800c10), ('vcvt.s16.f16', 0xf2800d10), ('vcvt.u16.f16', 0xf3800d10)): neon(n, DD + '}64.16', w | q)
same('vsmmla.s8', 'Q1Q2Q3', 0xfc200c40); same('vummla.u8', 'Q1Q2Q3', 0xfc200c50); same('vusmmla.s8', 'Q1Q2Q3', 0xfca00c40); same('vmmla.bf16', 'Q1Q2Q3', 0xfc000c40)
for n, w in (('vfmab', 0), ('vfmat', 0x40)): same(n + '.bf16', 'Q1Q2Q3', 0xfc300810 | w); same(n + '.bf16', 'Q1Q2D3x9', 0xfe300810 | w)
neon('vcvt.bf16.f32', 'D1Q3', 0xf3b60640)

def apart(n, f):
    """Where the destination may not be a source: elements of 32 bits that become wider or turn, and loads."""
    if f[:3] != 'q13': return ''
    if n.startswith('vldr') and 'i' in f: return 'M'
    if n.startswith('vldr') and 'v' in f: return 'N'
    if n[-4:] not in ('.i32', '.s32', '.u32', '.f32') or 'q17' not in f: return ''
    if n.startswith(('vcadd.i', 'vhcadd')): return 'M'
    if n.startswith(('vcmul.', 'vmullb.', 'vmullt.')): return 'NM'
    if n.startswith('vqdmull'): return 'NM' if 'q1' in f[6:] else 'N'
    return ''

ROWS[:] = sorted(((n, f + apart(n, f), w, s) for n, f, w, s in ROWS), key=lambda r: r[0])
if __name__ == '__main__':
    out = '''//! MVE, the rest of ARMv8.1-M, and what ARMv8-A got after its first version.
//!
//! Made by tools/gen_arm_table.py, which holds them as the manuals write them. Change the script, not this
//! file.

/// `form`: the operands, see arm_more.sig. `sets`: 1 Thumb, 2 A32, 4 it may have a condition.
pub const Row = struct { name: []const u8, form: []const u8, word: u32, sets: u8 };

/// Sorted by name; those of one name are tried in this order.
pub const rows = [_]Row{
'''
    for n, f, w, s in ROWS: out += '    .{ .name = "%s", .form = "%s", .word = 0x%08x, .sets = %d },\n' % (n, f, w, s)
    open(sys.argv[1], 'w', newline='\n').write(out + '};\n')
    print(len(ROWS), 'rows')
