#!/usr/bin/env python3
"""Writes src/assembler/x86_evex_table.sig: the forms of AVX-512, as in the manual of Intel (volume 2).

    python tools/gen_x86_evex.py src/assembler/x86_evex_table.sig

One line is one form for all its lengths:

    name  prefix.map.w opcode[/digit]  operands  tuple  lengths  flags

Operands, in the order of Intel syntax; the letter after ':' says where it goes (r ModRM.reg, m ModRM.rm,
v EVEX.vvvv, i immediate):
    V  a register of the full length       H Q E  of a half, a quarter, an eighth of it (at least xmm)
    X Y Z  xmm, ymm, zmm   K a mask   R L  a 32-bit and a 64-bit general register   I  8 bits
    m as in Vm: or memory;   M alone: only memory;   SV SH: memory with an index register V, H
Tuple (what the displacement counts in): fvN, hvN, qvN (full, half and quarter vector, broadcast of N
bytes), fvm hvm qvm ovm, m128, dup, tN (N bytes).
Lengths: x y z, or l when the length does not matter.
Flags: k a mask, z zeroing too, e rounding, s only {sae}, n the mask is needed.
"""
import collections
import sys

T = []


def E(name, enc, ops, tup='-', lens='xyz', fl='kz'):
    p, op = enc.split()
    digit = 0
    if '/' in op:
        op, digit = op.split('/')
    pp, m, w = p.split('.')
    T.append((name, {'np': 0, '66': 1, 'f3': 2, 'f2': 3}[pp], {'0f': 1, '38': 2, '3a': 3, '5': 5, '6': 6}[m], int(w), int(op, 16), int(digit), ops.split(), tup, lens, fl))


RVM = 'V:r V:v Vm:m'
RM = 'V:r Vm:m'
SVM = 'X:r X:v Xm:m'


def fp(n, op, packed='e', scalar='e', half=True, kind='kz'):
    """add, mul, ...: ps pd ss sd and, with FP16, ph sh"""
    e = lambda f: kind + f
    E(n + 'ps', 'np.0f.0 ' + op, RVM, 'fv4', fl=e(packed)); E(n + 'pd', '66.0f.1 ' + op, RVM, 'fv8', fl=e(packed))
    if scalar is None:
        return
    E(n + 'ss', 'f3.0f.0 ' + op, SVM, 't4', 'l', e(scalar)); E(n + 'sd', 'f2.0f.1 ' + op, SVM, 't8', 'l', e(scalar))
    if half:
        E(n + 'ph', 'np.5.0 ' + op, RVM, 'fv2', fl=e(packed)); E(n + 'sh', 'f3.5.0 ' + op, SVM, 't2', 'l', e(scalar))


for n, op in (('vadd', '58'), ('vmul', '59'), ('vsub', '5c'), ('vdiv', '5e')):
    fp(n, op)
fp('vmin', '5d', 's', 's'); fp('vmax', '5f', 's', 's')
for n, op in (('vand', '54'), ('vandn', '55'), ('vor', '56'), ('vxor', '57'), ('vunpckl', '14'), ('vunpckh', '15')):
    fp(n, op, '', None)
for t, e, tu in (('ps', 'np.0f.0', 'fv4'), ('pd', '66.0f.1', 'fv8'), ('ph', 'np.5.0', 'fv2')):
    E('vsqrt' + t, e + ' 51', RM, tu, fl='kze')
for t, e, tu in (('ss', 'f3.0f.0', 't4'), ('sd', 'f2.0f.1', 't8'), ('sh', 'f3.5.0', 't2')):
    E('vsqrt' + t, e + ' 51', SVM, tu, 'l', 'kze')
E('vshufps', 'np.0f.0 c6', RVM + ' I:i', 'fv4'); E('vshufpd', '66.0f.1 c6', RVM + ' I:i', 'fv8')
for t, e, tu in (('ps', 'np.0f.0', 'fv4'), ('pd', '66.0f.1', 'fv8'), ('ph', 'np.3a.0', 'fv2')):
    E('vcmp' + t, e + ' c2', 'K:r V:v Vm:m I:i', tu, fl='ks')
for t, e, tu in (('ss', 'f3.0f.0', 't4'), ('sd', 'f2.0f.1', 't8'), ('sh', 'f3.3a.0', 't2')):
    E('vcmp' + t, e + ' c2', 'K:r X:v Xm:m I:i', tu, 'l', 'ks')
for n, op in (('vcomis', '2f'), ('vucomis', '2e')):
    E(n + 's', 'np.0f.0 ' + op, 'X:r Xm:m', 't4', 'l', 's'); E(n + 'd', '66.0f.1 ' + op, 'X:r Xm:m', 't8', 'l', 's')
    E(n + 'h', 'np.5.0 ' + op, 'X:r Xm:m', 't2', 'l', 's')

# moves
for n, p, a, b in (('vmovaps', 'np.0f.0', '28', '29'), ('vmovapd', '66.0f.1', '28', '29'), ('vmovups', 'np.0f.0', '10', '11'), ('vmovupd', '66.0f.1', '10', '11'),
                   ('vmovdqa32', '66.0f.0', '6f', '7f'), ('vmovdqa64', '66.0f.1', '6f', '7f'), ('vmovdqu32', 'f3.0f.0', '6f', '7f'), ('vmovdqu64', 'f3.0f.1', '6f', '7f'),
                   ('vmovdqu8', 'f2.0f.0', '6f', '7f'), ('vmovdqu16', 'f2.0f.1', '6f', '7f')):
    E(n, p + ' ' + a, RM, 'fvm'); E(n, p + ' ' + b, 'Vm:m V:r', 'fvm')
for n, p, tu in (('vmovss', 'f3.0f.0', 't4'), ('vmovsd', 'f2.0f.1', 't8'), ('vmovsh', 'f3.5.0', 't2')):
    E(n, p + ' 10', 'X:r M:m', tu, 'l'); E(n, p + ' 11', 'M:m X:r', tu, 'l', 'k'); E(n, p + ' 10', 'X:r X:v X:m', '-', 'l')
E('vmovddup', 'f2.0f.1 12', RM, 'dup'); E('vmovshdup', 'f3.0f.0 16', RM, 'fvm'); E('vmovsldup', 'f3.0f.0 12', RM, 'fvm')
E('vmovhlps', 'np.0f.0 12', 'X:r X:v X:m', '-', 'x', ''); E('vmovlhps', 'np.0f.0 16', 'X:r X:v X:m', '-', 'x', '')
for n, op, st in (('vmovl', '12', '13'), ('vmovh', '16', '17')):
    for t, p in (('ps', 'np.0f.0'), ('pd', '66.0f.1')):
        E(n + t, p + ' ' + op, 'X:r X:v M:m', 't8', 'x', ''); E(n + t, p + ' ' + st, 'M:m X:r', 't8', 'x', '')
E('vmovd', '66.0f.0 6e', 'X:r Rm:m', 't4', 'x', ''); E('vmovd', '66.0f.0 7e', 'Rm:m X:r', 't4', 'x', '')
E('vmovq', 'f3.0f.1 7e', 'X:r Xm:m', 't8', 'x', ''); E('vmovq', '66.0f.1 d6', 'Xm:m X:r', 't8', 'x', '')
E('vmovq', '66.0f.1 6e', 'X:r Lm:m', 't8', 'x', ''); E('vmovq', '66.0f.1 7e', 'Lm:m X:r', 't8', 'x', '')
E('vmovw', '66.5.0 6e', 'X:r Rm:m', 't2', 'x', ''); E('vmovw', '66.5.0 7e', 'Rm:m X:r', 't2', 'x', '')
E('vmovntps', 'np.0f.0 2b', 'M:m V:r', 'fvm', fl=''); E('vmovntpd', '66.0f.1 2b', 'M:m V:r', 'fvm', fl=''); E('vmovntdq', '66.0f.0 e7', 'M:m V:r', 'fvm', fl='')
E('vmovntdqa', '66.38.0 2a', 'V:r M:m', 'fvm', fl='')

# conversions: to the same length, to twice and to half of it
for n, e, tu, f in (('dq2ps', 'np.0f.0 5b', 'fv4', 'e'), ('ps2dq', '66.0f.0 5b', 'fv4', 'e'), ('tps2dq', 'f3.0f.0 5b', 'fv4', 's'), ('udq2ps', 'f2.0f.0 7a', 'fv4', 'e'),
                    ('ps2udq', 'np.0f.0 79', 'fv4', 'e'), ('tps2udq', 'np.0f.0 78', 'fv4', 's'), ('qq2pd', 'f3.0f.1 e6', 'fv8', 'e'), ('uqq2pd', 'f3.0f.1 7a', 'fv8', 'e'),
                    ('pd2qq', '66.0f.1 7b', 'fv8', 'e'), ('pd2uqq', '66.0f.1 79', 'fv8', 'e'), ('tpd2qq', '66.0f.1 7a', 'fv8', 's'), ('tpd2uqq', '66.0f.1 78', 'fv8', 's'),
                    ('ph2w', '66.5.0 7d', 'fv2', 'e'), ('ph2uw', 'np.5.0 7d', 'fv2', 'e'), ('tph2w', '66.5.0 7c', 'fv2', 's'), ('tph2uw', 'np.5.0 7c', 'fv2', 's'),
                    ('w2ph', 'f3.5.0 7d', 'fv2', 'e'), ('uw2ph', 'f2.5.0 7d', 'fv2', 'e')):
    E(('vcvtt' if n[0] == 't' else 'vcvt') + n.lstrip('t'), e, RM, tu, fl='kz' + f)
for n, e, tu, f in (('dq2pd', 'f3.0f.0 e6', 'hv4', ''), ('udq2pd', 'f3.0f.0 7a', 'hv4', ''), ('ps2pd', 'np.0f.0 5a', 'hv4', 's'), ('ps2qq', '66.0f.0 7b', 'hv4', 'e'),
                    ('ps2uqq', '66.0f.0 79', 'hv4', 'e'), ('tps2qq', '66.0f.0 7a', 'hv4', 's'), ('tps2uqq', '66.0f.0 78', 'hv4', 's'), ('ph2ps', '66.38.0 13', 'hvm', 's'),
                    ('ph2psx', '66.6.0 13', 'hv2', 's'), ('ph2dq', '66.5.0 5b', 'hv2', 'e'), ('tph2dq', 'f3.5.0 5b', 'hv2', 's'), ('ph2udq', 'np.5.0 79', 'hv2', 'e'),
                    ('tph2udq', 'np.5.0 78', 'hv2', 's')):
    E(('vcvtt' if n[0] == 't' else 'vcvt') + n.lstrip('t'), e, 'V:r Hm:m', tu, fl='kz' + f)
for n, e, tu, f in (('pd2dq', 'f2.0f.1 e6', 'fv8', 'e'), ('tpd2dq', '66.0f.1 e6', 'fv8', 's'), ('pd2ps', '66.0f.1 5a', 'fv8', 'e'), ('pd2udq', 'np.0f.1 79', 'fv8', 'e'),
                    ('tpd2udq', 'np.0f.1 78', 'fv8', 's'), ('qq2ps', 'np.0f.1 5b', 'fv8', 'e'), ('uqq2ps', 'f2.0f.1 7a', 'fv8', 'e'), ('ps2phx', '66.5.0 1d', 'fv4', 'e'),
                    ('dq2ph', 'np.5.0 5b', 'fv4', 'e'), ('udq2ph', 'f2.5.0 7a', 'fv4', 'e'), ('neps2bf16', 'f3.38.0 72', 'fv4', '')):
    E(('vcvtt' if n[0] == 't' else 'vcvt') + n.lstrip('t'), e, 'H:r Vm:m', tu, fl='kz' + f)
for n, e, f in (('ph2pd', 'np.5.0 5a', 's'), ('ph2qq', '66.5.0 7b', 'e'), ('ph2uqq', '66.5.0 79', 'e'), ('tph2qq', '66.5.0 7a', 's'), ('tph2uqq', '66.5.0 78', 's')):
    E(('vcvtt' if n[0] == 't' else 'vcvt') + n.lstrip('t'), e, 'V:r Qm:m', 'qv2', fl='kz' + f)
for n, e in (('pd2ph', '66.5.1 5a'), ('qq2ph', 'np.5.1 5b'), ('uqq2ph', 'f2.5.1 7a')):
    E('vcvt' + n, e, 'Q:r Vm:m', 'fv8', fl='kze')
E('vcvtps2ph', '66.3a.0 1d', 'Hm:m V:r I:i', 'hvm', fl='kzs')
E('vcvtne2ps2bf16', 'f2.38.0 72', RVM, 'fv4'); E('vdpbf16ps', 'f3.38.0 52', RVM, 'fv4')
for n, e, tu, f in (('ss2sd', 'f3.0f.0 5a', 't4', 's'), ('sd2ss', 'f2.0f.1 5a', 't8', 'e'), ('sh2ss', 'np.6.0 13', 't2', 's'), ('ss2sh', 'np.5.0 1d', 't4', 'e'),
                    ('sd2sh', 'f2.5.1 5a', 't8', 'e'), ('sh2sd', 'f3.5.0 5a', 't2', 's')):
    E('vcvt' + n, e, SVM, tu, 'l', 'kz' + f)
for t, p, m, tu in (('ss', 'f3', '0f', 't4'), ('sd', 'f2', '0f', 't8'), ('sh', 'f3', '5', 't2')):
    for w, g in ((0, 'R'), (1, 'L')):
        for n, op in (('vcvtsi2', '2a'), ('vcvtusi2', '7b')):
            # A double holds every number of 32 bits: nothing to round.
            E(n + t, f'{p}.{m}.{w} {op}', f'X:r X:v {g}m:m', 't8' if w else 't4', 'l', '' if t == 'sd' and not w else 'e')
        for a, b, op, f in (('vcvt', 'si', '2d', 'e'), ('vcvtt', 'si', '2c', 's'), ('vcvt', 'usi', '79', 'e'), ('vcvtt', 'usi', '78', 's')):
            E(a + t + '2' + b, f'{p}.{m}.{w} {op}', f'{g}:r Xm:m', tu, 'l', f)

# a * b + c
for form, base in (('132', 0x90), ('213', 0xa0), ('231', 0xb0)):
    for n, o in (('vfmaddsub', 6), ('vfmsubadd', 7), ('vfmadd', 8), ('vfmsub', 10), ('vfnmadd', 12), ('vfnmsub', 14)):
        for t, p, tu in (('ps', '66.38.0', '4'), ('pd', '66.38.1', '8'), ('ph', '66.6.0', '2')):
            E(n + form + t, p + ' %x' % (base + o), RVM, 'fv' + tu, fl='kze')
            if o >= 8:
                E(n + form + 's' + {'s': 's', 'd': 'd', 'h': 'h'}[t[1]], p + ' %x' % (base + o + 1), SVM, 't' + tu, 'l', 'kze')
for n, p, o in (('vfmadd', 'f3', 0x56), ('vfcmadd', 'f2', 0x56), ('vfmul', 'f3', 0xd6), ('vfcmul', 'f2', 0xd6)):
    E(n + 'cph', f'{p}.6.0 {o:x}', RVM, 'fv4', fl='kze'); E(n + 'csh', f'{p}.6.0 {o + 1:x}', SVM, 't4', 'l', 'kze')


def two(n, a, b, op, ops=RVM, lens='xyz', fl='kz', m='38', p='66'):
    """n + a for 4 bytes with W0, n + b for 8 with W1"""
    E(n + a, f'{p}.{m}.0 {op}', ops, 'fv4', lens, fl); E(n + b, f'{p}.{m}.1 {op}', ops, 'fv8', lens, fl)


def scalars(n, op, ops, fl, m='38'):
    E(n + 'ss', f'66.{m}.0 {op}', ops, 't4', 'l', fl); E(n + 'sd', f'66.{m}.1 {op}', ops, 't8', 'l', fl)


# parts of numbers, approximations
RVMI = RVM + ' I:i'
RMI = RM + ' I:i'
two('vrange', 'ps', 'pd', '50', RVMI, fl='kzs', m='3a'); scalars('vrange', '51', SVM + ' I:i', 'kzs', '3a')
two('vfixupimm', 'ps', 'pd', '54', RVMI, fl='kzs', m='3a'); scalars('vfixupimm', '55', SVM + ' I:i', 'kzs', '3a')
for n, op in (('vreduce', '56'), ('vgetmant', '26')):
    two(n, 'ps', 'pd', op, RMI, fl='kzs', m='3a'); scalars(n, '%x' % (int(op, 16) + 1), SVM + ' I:i', 'kzs', '3a')
    E(n + 'ph', 'np.3a.0 ' + op, RMI, 'fv2', fl='kzs'); E(n + 'sh', 'np.3a.0 %x' % (int(op, 16) + 1), SVM + ' I:i', 't2', 'l', 'kzs')
for t, e, ops, tu, l in (('ps', '66.3a.0 08', RMI, 'fv4', 'xyz'), ('pd', '66.3a.1 09', RMI, 'fv8', 'xyz'), ('ph', 'np.3a.0 08', RMI, 'fv2', 'xyz'),
                         ('ss', '66.3a.0 0a', SVM + ' I:i', 't4', 'l'), ('sd', '66.3a.1 0b', SVM + ' I:i', 't8', 'l'), ('sh', 'np.3a.0 0a', SVM + ' I:i', 't2', 'l')):
    E('vrndscale' + t, e, ops, tu, l, 'kzs')
for n, op, f, ops in (('vgetexp', 0x42, 's', RM), ('vscalef', 0x2c, 'e', RVM)):
    two(n, 'ps', 'pd', '%x' % op, ops, fl='kz' + f); scalars(n, '%x' % (op + 1), SVM, 'kz' + f)
    E(n + 'ph', '66.6.0 %x' % op, ops, 'fv2', fl='kz' + f); E(n + 'sh', '66.6.0 %x' % (op + 1), SVM, 't2', 'l', 'kz' + f)
for n, op in (('vrcp', 0x4c), ('vrsqrt', 0x4e)):
    two(n + '14', 'ps', 'pd', '%x' % op, RM); scalars(n + '14', '%x' % (op + 1), SVM, 'kz')
    E(n + 'ph', '66.6.0 %x' % op, RM, 'fv2'); E(n + 'sh', '66.6.0 %x' % (op + 1), SVM, 't2', 'l')
two('vfpclass', 'ps', 'pd', '66', 'K:r Vm:m I:i', fl='k', m='3a'); scalars('vfpclass', '67', 'K:r Xm:m I:i', 'k', '3a')
E('vfpclassph', 'np.3a.0 66', 'K:r Vm:m I:i', 'fv2', fl='k'); E('vfpclasssh', 'np.3a.0 67', 'K:r Xm:m I:i', 't2', 'l', 'k')

# one value or a few to all places
for n, e, s, tu, l in (('vbroadcastss', '0 18', 'Xm', 't4', 'xyz'), ('vbroadcastsd', '1 19', 'Xm', 't8', 'yz'), ('vbroadcastf32x2', '0 19', 'Xm', 't8', 'yz'),
                       ('vbroadcastf32x4', '0 1a', 'M', 't16', 'yz'), ('vbroadcastf64x2', '1 1a', 'M', 't16', 'yz'), ('vbroadcastf32x8', '0 1b', 'M', 't32', 'z'),
                       ('vbroadcastf64x4', '1 1b', 'M', 't32', 'z'), ('vbroadcasti32x2', '0 59', 'Xm', 't8', 'xyz'), ('vbroadcasti32x4', '0 5a', 'M', 't16', 'yz'),
                       ('vbroadcasti64x2', '1 5a', 'M', 't16', 'yz'), ('vbroadcasti32x8', '0 5b', 'M', 't32', 'z'), ('vbroadcasti64x4', '1 5b', 'M', 't32', 'z'),
                       ('vpbroadcastb', '0 78', 'Xm', 't1', 'xyz'), ('vpbroadcastw', '0 79', 'Xm', 't2', 'xyz'), ('vpbroadcastd', '0 58', 'Xm', 't4', 'xyz'), ('vpbroadcastq', '1 59', 'Xm', 't8', 'xyz'),
                       ('vpbroadcastb', '0 7a', 'R', '-', 'xyz'), ('vpbroadcastw', '0 7b', 'R', '-', 'xyz'), ('vpbroadcastd', '0 7c', 'R', '-', 'xyz'), ('vpbroadcastq', '1 7c', 'L', '-', 'xyz')):
    E(n, '66.38.' + e, f'V:r {s}:m', tu, l)
E('vpbroadcastmb2q', 'f3.38.1 2a', 'V:r K:m', fl=''); E('vpbroadcastmw2d', 'f3.38.0 3a', 'V:r K:m', fl='')

# parts of a register
for n, w, op, s, tu, l in (('f32x4', 0, 0x18, 'X', 't16', 'yz'), ('f64x2', 1, 0x18, 'X', 't16', 'yz'), ('f32x8', 0, 0x1a, 'Y', 't32', 'z'), ('f64x4', 1, 0x1a, 'Y', 't32', 'z')):
    for k, o in ((n, op), (n.replace('f', 'i'), op + 0x20)):
        E('vinsert' + k, f'66.3a.{w} {o:x}', f'V:r V:v {s}m:m I:i', tu, l); E('vextract' + k, f'66.3a.{w} {o + 1:x}', f'{s}m:m V:r I:i', tu, l)
E('vinsertps', '66.3a.0 21', SVM + ' I:i', 't4', 'x', ''); E('vextractps', '66.3a.0 17', 'Rm:m X:r I:i', 't4', 'x', '')
E('vpextrw', '66.0f.0 c5', 'R:r X:m I:i', '-', 'x', '')
for n, op, w, g, tu in (('b', 0x14, 0, 'R', 't1'), ('w', 0x15, 0, 'R', 't2'), ('d', 0x16, 0, 'R', 't4'), ('q', 0x16, 1, 'L', 't8')):
    E('vpextr' + n, f'66.3a.{w} {op:x}', g + 'm:m X:r I:i', tu, 'x', '')
for n, e, g, tu in (('b', '3a.0 20', 'R', 't1'), ('w', '0f.0 c4', 'R', 't2'), ('d', '3a.0 22', 'R', 't4'), ('q', '3a.1 22', 'L', 't8')):
    E('vpinsr' + n, '66.' + e, f'X:r X:v {g}m:m I:i', tu, 'x', '')
two('valign', 'd', 'q', '03', RVMI, m='3a'); E('vpalignr', '66.3a.0 0f', RVMI, 'fvm')

# permutations
two('vperm', 'd', 'q', '36', lens='yz'); two('vperm', 'ps', 'pd', '16', lens='yz')
E('vpermq', '66.3a.1 00', RMI, 'fv8', 'yz'); E('vpermpd', '66.3a.1 01', RMI, 'fv8', 'yz')
two('vpermi2', 'd', 'q', '76'); two('vpermi2', 'ps', 'pd', '77'); two('vpermt2', 'd', 'q', '7e'); two('vpermt2', 'ps', 'pd', '7f')
E('vpermilps', '66.38.0 0c', RVM, 'fv4'); E('vpermilpd', '66.38.1 0d', RVM, 'fv8'); E('vpermilps', '66.3a.0 04', RMI, 'fv4'); E('vpermilpd', '66.3a.1 05', RMI, 'fv8')
two('vshuff', '32x4', '64x2', '23', RVMI, 'yz', m='3a'); two('vshufi', '32x4', '64x2', '43', RVMI, 'yz', m='3a')
E('vpshufd', '66.0f.0 70', RMI, 'fv4'); E('vpshufhw', 'f3.0f.0 70', RMI, 'fvm'); E('vpshuflw', 'f2.0f.0 70', RMI, 'fvm')
for n, a, b in (('vcompress', '8a', None), ('vpcompress', '8b', 1), ('vexpand', '88', None), ('vpexpand', '89', 1)):
    ops = 'Vm:m V:r' if 'comp' in n else RM
    x = ('d', 'q') if b else ('ps', 'pd')
    E(n + x[0], '66.38.0 ' + a, ops, 't4'); E(n + x[1], '66.38.1 ' + a, ops, 't8')
E('vpcompressb', '66.38.0 63', 'Vm:m V:r', 't1'); E('vpcompressw', '66.38.1 63', 'Vm:m V:r', 't2'); E('vpexpandb', '66.38.0 62', RM, 't1'); E('vpexpandw', '66.38.1 62', RM, 't2')
two('vblendm', 'ps', 'pd', '65'); two('vpblendm', 'd', 'q', '64')


def bytes_(n, a, b, op, ops=RVM, fl='kz', p='66', m='38'):
    """n + a for bytes with W0, n + b for words with W1, from memory of the full length"""
    E(n + a, f'{p}.{m}.0 {op}', ops, 'fvm', fl=fl); E(n + b, f'{p}.{m}.1 {op}', ops, 'fvm', fl=fl)


bytes_('vpblendm', 'b', 'w', '66'); bytes_('vperm', 'b', 'w', '8d'); bytes_('vpermi2', 'b', 'w', '75'); bytes_('vpermt2', 'b', 'w', '7d')

# whole numbers
for n, op in dict(vpaddb='fc', vpaddw='fd', vpaddsb='ec', vpaddsw='ed', vpaddusb='dc', vpaddusw='dd', vpsubb='f8', vpsubw='f9', vpsubsb='e8', vpsubsw='e9', vpsubusb='d8', vpsubusw='d9',
                  vpavgb='e0', vpavgw='e3', vpmaddwd='f5', vpmulhuw='e4', vpmulhw='e5', vpmullw='d5', vpminsw='ea', vpminub='da', vpmaxsw='ee', vpmaxub='de', vpacksswb='63', vpackuswb='67',
                  vpunpcklbw='60', vpunpcklwd='61', vpunpckhbw='68', vpunpckhwd='69').items():
    E(n, '66.0f.0 ' + op, RVM, 'fvm')
for n, op in dict(vpshufb='00', vpmaddubsw='04', vpmulhrsw='0b', vpminsb='38', vpminuw='3a', vpmaxsb='3c', vpmaxuw='3e', vgf2p8mulb='cf').items():
    E(n, '66.38.0 ' + op, RVM, 'fvm')
for n, op in dict(vpaddd='fe', vpsubd='fa', vpackssdw='6b', vpunpckldq='62', vpunpckhdq='6a').items():
    E(n, '66.0f.0 ' + op, RVM, 'fv4')
for n, op in dict(vpaddq='d4', vpsubq='fb', vpmuludq='f4', vpunpcklqdq='6c', vpunpckhqdq='6d').items():
    E(n, '66.0f.1 ' + op, RVM, 'fv8')
for n, op in dict(vpand='db', vpandn='df', vpor='eb', vpxor='ef').items():
    two(n, 'd', 'q', op, m='0f')
E('vpackusdw', '66.38.0 2b', RVM, 'fv4'); E('vpmuldq', '66.38.1 28', RVM, 'fv8')
two('vpmull', 'd', 'q', '40'); two('vpmins', 'd', 'q', '39'); two('vpminu', 'd', 'q', '3b'); two('vpmaxs', 'd', 'q', '3d'); two('vpmaxu', 'd', 'q', '3f')
E('vpabsb', '66.38.0 1c', RM, 'fvm'); E('vpabsw', '66.38.0 1d', RM, 'fvm'); E('vpabsd', '66.38.0 1e', RM, 'fv4'); E('vpabsq', '66.38.1 1f', RM, 'fv8')
two('vpconflict', 'd', 'q', 'c4', RM); two('vplzcnt', 'd', 'q', '44', RM); two('vpopcnt', 'd', 'q', '55', RM); bytes_('vpopcnt', 'b', 'w', '54', RM)
two('vpternlog', 'd', 'q', '25', RVMI, m='3a')
KVM = 'K:r V:v Vm:m'
for n, e, tu in (('eqb', '66.0f.0 74', 'fvm'), ('eqw', '66.0f.0 75', 'fvm'), ('eqd', '66.0f.0 76', 'fv4'), ('eqq', '66.38.1 29', 'fv8'),
                 ('gtb', '66.0f.0 64', 'fvm'), ('gtw', '66.0f.0 65', 'fvm'), ('gtd', '66.0f.0 66', 'fv4'), ('gtq', '66.38.1 37', 'fv8')):
    E('vpcmp' + n, e, KVM, tu, fl='k')
bytes_('vpcmp', 'b', 'w', '3f', KVM + ' I:i', 'k', m='3a'); bytes_('vpcmpu', 'b', 'w', '3e', KVM + ' I:i', 'k', m='3a')
two('vpcmp', 'd', 'q', '1f', KVM + ' I:i', fl='k', m='3a'); two('vpcmpu', 'd', 'q', '1e', KVM + ' I:i', fl='k', m='3a')
for n, p in (('vptestm', '66'), ('vptestnm', 'f3')):
    bytes_(n, 'b', 'w', '26', KVM, 'k', p); two(n, 'd', 'q', '27', KVM, fl='k', p=p)
two('vp2intersect', 'd', 'q', '68', KVM, fl='', p='f2')
E('vpshufbitqmb', '66.38.0 8f', KVM, 'fvm', fl='k')
E('vpsadbw', '66.0f.0 f6', RVM, 'fvm', fl=''); E('vdbpsadbw', '66.3a.0 42', RVMI, 'fvm')

# shifts
BY = 'V:r V:v Xm:m'
IM = 'V:v Vm:m I:i'
for n, op, w in (('vpsllw', 'f1', 0), ('vpslld', 'f2', 0), ('vpsllq', 'f3', 1), ('vpsrlw', 'd1', 0), ('vpsrld', 'd2', 0), ('vpsrlq', 'd3', 1), ('vpsraw', 'e1', 0), ('vpsrad', 'e2', 0), ('vpsraq', 'e2', 1)):
    E(n, f'66.0f.{w} {op}', BY, 'm128')
for n, e, tu in (('vpsllw', '0 71/6', 'fvm'), ('vpslld', '0 72/6', 'fv4'), ('vpsllq', '1 73/6', 'fv8'), ('vpsrlw', '0 71/2', 'fvm'), ('vpsrld', '0 72/2', 'fv4'), ('vpsrlq', '1 73/2', 'fv8'),
                 ('vpsraw', '0 71/4', 'fvm'), ('vpsrad', '0 72/4', 'fv4'), ('vpsraq', '1 72/4', 'fv8'), ('vprold', '0 72/1', 'fv4'), ('vprolq', '1 72/1', 'fv8'), ('vprord', '0 72/0', 'fv4'), ('vprorq', '1 72/0', 'fv8')):
    E(n, '66.0f.' + e, IM, tu)
E('vpslldq', '66.0f.0 73/7', IM, 'fvm', fl=''); E('vpsrldq', '66.0f.0 73/3', IM, 'fvm', fl='')
two('vprolv', 'd', 'q', '15'); two('vprorv', 'd', 'q', '14'); two('vpsllv', 'd', 'q', '47'); two('vpsrlv', 'd', 'q', '45'); two('vpsrav', 'd', 'q', '46')
for n, op in (('vpsllvw', '12'), ('vpsrlvw', '10'), ('vpsravw', '11')):
    E(n, '66.38.1 ' + op, RVM, 'fvm')
for n, op in (('vpshld', 0x70), ('vpshrd', 0x72)):
    E(n + 'w', f'66.3a.1 {op:x}', RVMI, 'fvm'); two(n, 'd', 'q', '%x' % (op + 1), RVMI, m='3a')
    E(n + 'vw', f'66.38.1 {op:x}', RVM, 'fvm'); two(n + 'v', 'd', 'q', '%x' % (op + 1))

# longer and shorter
for i, (n, s, tu) in enumerate((('bw', 'H', 'hvm'), ('bd', 'Q', 'qvm'), ('bq', 'E', 'ovm'), ('wd', 'H', 'hvm'), ('wq', 'Q', 'qvm'), ('dq', 'H', 'hvm'))):
    E('vpmovsx' + n, '66.38.0 %x' % (0x20 + i), f'V:r {s}m:m', tu); E('vpmovzx' + n, '66.38.0 %x' % (0x30 + i), f'V:r {s}m:m', tu)
    low = {'bw': 'wb', 'bd': 'db', 'bq': 'qb', 'wd': 'dw', 'wq': 'qw', 'dq': 'qd'}[n]
    o = {'wb': 0, 'db': 1, 'qb': 2, 'dw': 3, 'qw': 4, 'qd': 5}[low]
    for k, base in (('', 0x30), ('s', 0x20), ('us', 0x10)):
        E('vpmov' + k + low, 'f3.38.0 %x' % (base + o), f'{s}m:m V:r', tu)
for n, w, op in (('b', 0, 0x28), ('w', 1, 0x28), ('d', 0, 0x38), ('q', 1, 0x38)):
    E('vpmovm2' + n, f'f3.38.{w} {op:x}', 'V:r K:m', fl=''); E(f'vpmov{n}2m', f'f3.38.{w} {op + 1:x}', 'K:r V:m', fl='')

# products summed up, bits, codes
for n, op in (('vpdpbusd', '50'), ('vpdpbusds', '51'), ('vpdpwssd', '52'), ('vpdpwssds', '53')):
    E(n, '66.38.0 ' + op, RVM, 'fv4')
E('vpmadd52luq', '66.38.1 b4', RVM, 'fv8'); E('vpmadd52huq', '66.38.1 b5', RVM, 'fv8'); E('vpmultishiftqb', '66.38.1 83', RVM, 'fv8')
E('vgf2p8affineqb', '66.3a.1 ce', RVMI, 'fv8'); E('vgf2p8affineinvqb', '66.3a.1 cf', RVMI, 'fv8')
for n, op in (('vaesenc', 'dc'), ('vaesenclast', 'dd'), ('vaesdec', 'de'), ('vaesdeclast', 'df')):
    E(n, '66.38.0 ' + op, RVM, 'fvm', fl='')
E('vpclmulqdq', '66.3a.0 44', RVMI, 'fvm', fl='')

# many addresses at once
for n, g, s in (('vpgather', 0x90, 0xa0), ('vgather', 0x92, 0xa2)):
    f = n == 'vgather'
    for i, k in ((0, 'd'), (1, 'q')):
        for t, w, tu in ((('ps', 0, 't4'), ('pd', 1, 't8')) if f else (('d', 0, 't4'), ('q', 1, 't8'))):
            r, x = 'V', 'SV'
            if k == 'd' and w == 1:
                x = 'SH'
            if k == 'q' and w == 0:
                r = 'H'
            E(n + k + t, f'66.38.{w} {g + i:x}', f'{r}:r {x}:m', tu, fl='kn'); E(n.replace('gather', 'scatter') + k + t, f'66.38.{w} {s + i:x}', f'{x}:m {r}:r', tu, fl='kn')

# what only Knights Landing and Knights Mill had
two('vexp2', 'ps', 'pd', 'c8', RM, 'z', 'kzs')
for n, op in (('vrcp28', 0xca), ('vrsqrt28', 0xcc)):
    two(n, 'ps', 'pd', '%x' % op, RM, 'z', 'kzs'); scalars(n, '%x' % (op + 1), SVM, 'kzs')
for n, k in (('gather', 1), ('scatter', 5)):
    for i in (0, 1):
        for q, op in (('d', 'c6'), ('q', 'c7')):
            for t, w, tu in (('ps', 0, 't4'), ('pd', 1, 't8')):
                E(f'v{n}pf{i}{q}{t}', f'66.38.{w} {op}/{k + i}', ('SH' if q == 'd' and w else 'SV') + ':m', tu, 'z', 'kn')
for n, op in (('v4fmadd', '9a'), ('v4fnmadd', 'aa')):
    E(n + 'ps', 'f2.38.0 ' + op, 'V:r V:v M:m', 'm128', 'z'); E(n + 'ss', 'f2.38.0 %x' % (int(op, 16) + 1), 'X:r X:v M:m', 'm128', 'l')
E('vp4dpwssd', 'f2.38.0 52', 'V:r V:v M:m', 'm128', 'z'); E('vp4dpwssds', 'f2.38.0 53', 'V:r V:v M:m', 'm128', 'z')

# AVX10.2
for n, op in (('vadd', '58'), ('vmul', '59'), ('vsub', '5c'), ('vdiv', '5e'), ('vmin', '5d'), ('vmax', '5f')):
    E(n + 'bf16', '66.5.0 ' + op, RVM, 'fv2')
E('vsqrtbf16', '66.5.0 51', RM, 'fv2'); E('vscalefbf16', 'np.6.0 2c', RVM, 'fv2'); E('vgetexpbf16', 'np.6.0 42', RM, 'fv2')
E('vrcpbf16', 'np.6.0 4c', RM, 'fv2'); E('vrsqrtbf16', 'np.6.0 4e', RM, 'fv2'); E('vcomisbf16', '66.5.0 2f', 'X:r Xm:m', 't2', 'l', '')
for n, op in (('vgetmant', '26'), ('vreduce', '56'), ('vrndscale', '08')):
    E(n + 'bf16', 'f2.3a.0 ' + op, RMI, 'fv2')
E('vfpclassbf16', 'f2.3a.0 66', 'K:r Vm:m I:i', 'fv2', fl='k'); E('vcmpbf16', 'f2.3a.0 c2', KVM + ' I:i', 'fv2', fl='k')
for form, base in (('132', 0x90), ('213', 0xa0), ('231', 0xb0)):
    for n, o in (('vfmadd', 8), ('vfmsub', 10), ('vfnmadd', 12), ('vfnmsub', 14)):
        E(n + form + 'bf16', 'np.6.0 %x' % (base + o), RVM, 'fv2')
two('vminmax', 'ps', 'pd', '52', RVMI, fl='kzs', m='3a'); scalars('vminmax', '53', SVM + ' I:i', 'kzs', '3a')
E('vminmaxph', 'np.3a.0 52', RVMI, 'fv2', fl='kzs'); E('vminmaxsh', 'np.3a.0 53', SVM + ' I:i', 't2', 'l', 'kzs'); E('vminmaxbf16', 'f2.3a.0 52', RVMI, 'fv2')
for n, op in (('vcomx', '2f'), ('vucomx', '2e')):
    E(n + 'ss', 'f3.0f.0 ' + op, 'X:r Xm:m', 't4', 'l', 's'); E(n + 'sd', 'f2.0f.1 ' + op, 'X:r Xm:m', 't8', 'l', 's'); E(n + 'sh', 'f3.5.0 ' + op, 'X:r Xm:m', 't2', 'l', 's')
for t, p, tu, f in (('ps', '66', 'fv4', True), ('ph', 'np', 'fv2', True), ('bf16', 'f2', 'fv2', False)):
    for u, op in (('ibs', 0x68), ('iubs', 0x6a)):
        E(f'vcvtt{t}2{u}', f'{p}.5.0 {op:x}', RM, tu, fl='kz' + 's' * f); E(f'vcvt{t}2{u}', f'{p}.5.0 {op + 1:x}', RM, tu, fl='kz' + 'e' * f)
for u, op in (('', '6d'), ('u', '6c')):
    E(f'vcvttps2{u}dqs', 'np.5.0 ' + op, RM, 'fv4', fl='kzs'); E(f'vcvttpd2{u}dqs', 'np.5.1 ' + op, 'H:r Vm:m', 'fv8', fl='kzs')
    E(f'vcvttps2{u}qqs', '66.5.0 ' + op, 'V:r Hm:m', 'hv4', fl='kzs'); E(f'vcvttpd2{u}qqs', '66.5.1 ' + op, RM, 'fv8', fl='kzs')
    for w, g in ((0, 'R'), (1, 'L')):
        E(f'vcvttss2{u}sis', f'f3.5.{w} {op}', f'{g}:r Xm:m', 't4', 'l', 's'); E(f'vcvttsd2{u}sis', f'f2.5.{w} {op}', f'{g}:r Xm:m', 't8', 'l', 's')
E('vmovrsb', 'f2.5.0 6f', 'V:r M:m', 'fvm'); E('vmovrsw', 'f2.5.1 6f', 'V:r M:m', 'fvm'); E('vmovrsd', 'f3.5.0 6f', 'V:r M:m', 'fvm'); E('vmovrsq', 'f3.5.1 6f', 'V:r M:m', 'fvm')
E('vdpphps', 'np.38.0 52', RVM, 'fv4'); E('vmpsadbw', 'f3.3a.0 42', RVMI, 'fvm'); E('vcvt2ps2phx', '66.38.0 67', RVM, 'fv4', fl='kze')
for n, p, o in (('bssd', 'f2', 0x50), ('bsud', 'f3', 0x50), ('buud', 'np', 0x50), ('wsud', 'f3', 0xd2), ('wusd', '66', 0xd2), ('wuud', 'np', 0xd2)):
    E('vpdp' + n, f'{p}.38.0 {o:x}', RVM, 'fv4'); E(f'vpdp{n}s', f'{p}.38.0 {o + 1:x}', RVM, 'fv4')
for n, e in (('bf8', '38.0 74'), ('bf8s', '5.0 74'), ('hf8', '5.0 18'), ('hf8s', '5.0 1b')):
    E('vcvt2ph2' + n, 'f2.' + e, RVM, 'fv2'); E('vcvtbiasph2' + n, 'np.' + e, 'H:r V:v Vm:m', 'fv2'); E('vcvtph2' + n, 'f3.' + e, 'H:r Vm:m', 'fv2')
E('vcvthf82ph', 'f2.5.0 1e', 'V:r Hm:m', 'hvm')
E('vmovd', 'f3.0f.0 7e', 'X:r Xm:m', 't4', 'x', ''); E('vmovw', 'f3.5.0 6e', 'X:r Xm:m', 't2', 'x', '')

if __name__ == '__main__':
    KIND = dict(V='v', H='h', Q='q', E='e', X='x', Y='y', Z='z', K='k', R='r32', L='r64', I='imm8', M='mem', SV='sv', SH='sh')
    by = collections.OrderedDict()
    for t in T:
        by.setdefault(t[0], []).append(t)
    names, rows = [], []
    ens, tups = set(), set()
    for n in sorted(by):
        names.append(f'    .{{ .name = "{n}", .first = {len(rows)}, .count = {len(by[n])} }},')
        for _, pp, m, w, op, digit, ops, tup, lens, fl in by[n]:
            en, ks, both = '', [], False
            for o in ops:
                k, r = o.split(':')
                if k.endswith('m'):
                    k, both = k[:-1], True
                en += r
                ks.append('.' + KIND[k])
            ks += ['.none'] * (4 - len(ks))
            tup = 'none' if tup == '-' else tup
            ens.add(en); tups.add(tup)
            ln = sum({'x': 1, 'y': 2, 'z': 4, 'l': 8}[c] for c in lens)
            f = ''.join(f', .{a} = true' for c, a in (('k', 'mask'), ('z', 'zero'), ('n', 'needs'), ('e', 'round'), ('s', 'sae')) if c in fl)
            rows.append(f'    .{{ .en = .{en}, .ops = .{{ {", ".join(ks)} }}{", .mem = true" if both else ""}, .lens = {ln}, .pp = {pp}, .map = {m}, .w = {w}, .op = 0x{op:02x}, .ext = {digit}, .tuple = .{tup}{f} }}, // {n}')
    s = '''//! The forms of AVX-512 that x86_evex.sig encodes: for each name one row for all its lengths.
//!
//! Made by tools/gen_x86_evex.py, which holds them as the manual of Intel writes them. Change the script,
//! not this file.

/// Which operand goes where: r ModRM.reg, m ModRM.rm, v EVEX.vvvv, i an immediate.
pub const En = enum(u8) { ''' + ', '.join(sorted(ens)) + ''' };
/// v: a register of the full length; h, q, e: of a half, a quarter and an eighth of it, at least xmm;
/// sv and sh: memory with a register v or h as index; mem: memory only.
pub const Kind = enum(u8) { none, v, h, q, e, x, y, k, r32, r64, imm8, mem, sv, sh };
/// What a short displacement counts in. fv, hv, qv: a full, half and quarter vector, or one element of so
/// many bytes for all places; t: so many bytes.
pub const Tuple = enum(u8) { ''' + ', '.join(sorted(tups)) + ''' };
pub const Row = struct {
    en: En,
    ops: [4]Kind,
    /// The operand m can also be memory.
    mem: bool = false,
    /// 1: 128 bits, 2: 256, 4: 512, 8: the length does not matter.
    lens: u8,
    pp: u8,
    map: u8,
    w: u8,
    op: u8,
    ext: u8,
    tuple: Tuple,
    mask: bool = false,
    zero: bool = false,
    /// The mask cannot be left out.
    needs: bool = false,
    /// {rn-sae} and its like.
    round: bool = false,
    /// {sae}
    sae: bool = false,

    pub fn count(r: *const Row) usize {
        for (r.ops, 0..) |o, i| if (o == .none) return i;
        return 4;
    }
};
pub const Name = struct { name: []const u8, first: u16, count: u16 };

/// Sorted by name.
pub const names = [_]Name{
''' + '\n'.join(names) + '''
};

pub const rows = [_]Row{
''' + '\n'.join(rows) + '\n};\n'
    open(sys.argv[1], 'w', newline='\n').write(s)
    print(len(names), 'names,', len(rows), 'rows')
