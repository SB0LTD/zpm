#!/usr/bin/env python3
"""Writes src/assembler/s390x_table.sig: the vector facility of z/Architecture, from the z13 to the z17,
as the Principles of Operation has it, and what the table in s390x.sig lacks: decimal and hexadecimal
floating point, compare and branch, instructions of an operating system.

    python tools/gen_s390x_table.py src/assembler/s390x_table.sig

An instruction has 48 bits, or the upper 32 or 16 of them, which its two upper ones say; places are
counted from the lowest one. One letter is one operand, in the order of the assembly:
    a b c d   vector registers at 36, 32, 28 and 12; their fifth bits are 3, 2, 1 and 0 of the field at 8
    e         one vector register in the places of b and c
    A B C     general registers at 36, 32, 28
    X S W     d(x,b), d(b), and d(v,b) with a vector register at 32 for the index
    m n o p   4 bits at 12, 16, 20, 24; M N O P the same when it may be left out
    g i j f   8 bits at 24, 16, 12, 32
    s u w     16 bits: at 16 with a sign, at 16 and at 12 without     l  12 bits at 20
    D q r     more general registers at 12, 20, 16 (C is the third of 32 bits, E too, which may be left out)    y  one at 16 and 28
    G H       4 bits at 28, H when it may be left out     Q R F  4 bits at 36, 32, 8
    k K       8 bits at 8 with a sign, without
    L         d(x,b) with a distance of 20 bits, T d(b) with one
    Y         d(b) of the second address, V the same with a length of 8 bits: d(l,b)
    U I Z     d(l,b) with a length of 8 bits at 32, of 4 bits at 36, d(r,b) with a register at 36
    z         the first and the last bit at 24 and 16 with the mark for zeros, a rotation at 8 that may be left out
    J         the distance to a label at 0, halved
"""
import sys

T = []


def E(n, op, form, *fixed):
    """`fixed`: (value, place)"""
    w = int(op, 16) >> 8 << 40 | int(op, 16) & 255
    for v, at in fixed: w |= v << at
    T.append((n, form, w))


SIZE = dict(zip('bhfgq', range(5)))


def many(form, names):
    """name:opcode with 2, 3 or 4 digits: the first bytes, but `last` below"""
    for x in names.split():
        n, op = x.split(':'); T.append((n, form, int(op, 16) << 48 - 4 * len(op)))


def ends(form, names):
    """The opcode is the first and the last byte."""
    for x in names.split(): E(*x.split(':'), form)


def sized(n, op, form, sizes, letter='m', suffix='', *fixed):
    """The general name with the size as an operand, and one name for each size."""
    at = {'m': 12, 'n': 16, 'o': 20, 'p': 24}[letter]
    k = form.index(letter)
    E(n + suffix, op, form, *fixed)
    for s in sizes: E(n + s + suffix, op, form[:k] + form[k + 1:], (SIZE[s], at), *fixed)


# Loads and stores.
for n, op in (('vl', 'e706'), ('vst', 'e70e')): E(n, op, 'aXM')
for n, op in (('vlm', 'e736'), ('vstm', 'e73e')): E(n, op, 'abSM')
E('vlbb', 'e707', 'aXm')
E('lcbb', 'e727', 'AXm')
for n, op in (('vll', 'e737'), ('vstl', 'e73f')): E(n, op, 'aBS')
for n, op in (('vlrlr', 'e637'), ('vstrlr', 'e63f')): E(n, op, 'dBS')
for n, op in (('vlrl', 'e635'), ('vstrl', 'e63d'), ('vpkz', 'e634'), ('vupkz', 'e63c')): E(n, op, 'dSf')
for s, l, t, i in (('b', 'e700', 'e708', 'e740'), ('h', 'e701', 'e709', 'e741'), ('g', 'e702', 'e70a', 'e742'), ('f', 'e703', 'e70b', 'e743')):
    E('vle' + s, l, 'aXm'); E('vste' + s, t, 'aXm'); E('vlei' + s, i, 'asm')
for s, l, t in (('h', 'e601', 'e609'), ('g', 'e602', 'e60a'), ('f', 'e603', 'e60b')):
    E('vlebr' + s, l, 'aXm'); E('vstebr' + s, t, 'aXm')
sized('vllez', 'e704', 'aXm', 'bhfg'); E('vllezlf', 'e704', 'aX', (6, 12))
sized('vllebrz', 'e604', 'aXm', 'hfg'); E('vllebrze', 'e604', 'aX', (6, 12))
sized('vlrep', 'e705', 'aXm', 'bhfg'); sized('vlbrrep', 'e605', 'aXm', 'hfg')
sized('vlbr', 'e606', 'aXm', 'hfgq'); sized('vstbr', 'e60e', 'aXm', 'hfgq')
sized('vler', 'e607', 'aXm', 'hfg'); sized('vster', 'e60f', 'aXm', 'hfg')
for n, op in (('vgef', 'e713'), ('vgeg', 'e712'), ('vscef', 'e71b'), ('vsceg', 'e71a')): E(n, op, 'aWm')

# Moves, constants, choices.
E('vlr', 'e756', 'ab')
sized('vlgv', 'e721', 'AbSm', 'bhfg'); sized('vlvg', 'e722', 'aBSm', 'bhfg'); E('vlvgp', 'e762', 'aBC')
E('vgbm', 'e744', 'au'); E('vzero', 'e744', 'a'); E('vone', 'e744', 'a', (0xffff, 16))
sized('vrepi', 'e745', 'asm', 'bhfg'); sized('vgm', 'e746', 'agim', 'bhfg')
sized('vrep', 'e74d', 'abum', 'bhfg')
E('vperm', 'e78c', 'abcd'); E('vsel', 'e78d', 'abcd'); E('vpdi', 'e784', 'abcm'); E('vbperm', 'e785', 'abc')
sized('vblend', 'e789', 'abcdp', 'bhfgq', 'p'); E('veval', 'e788', 'abcdi')
sized('vmrh', 'e761', 'abcm', 'bhfg'); sized('vmrl', 'e760', 'abcm', 'bhfg')
sized('vpk', 'e794', 'abcm', 'hfg')
for n, op in (('vpks', 'e797'), ('vpkls', 'e795')):
    E(n, op, 'abcmo')
    for s in 'hfg': E(n + s, op, 'abc', (SIZE[s], 12)); E(n + s + 's', op, 'abc', (SIZE[s], 12), (1, 20))
sized('vseg', 'e75f', 'abm', 'bhf')
for n, op, w in (('vuph', 'e7d7', 0), ('vuplh', 'e7d5', 0), ('vupl', 'e7d6', 1), ('vupll', 'e7d4', 0)):
    E(n, op, 'abm')
    for s in 'bhfg': E(n + s + ('w' if w and s == 'h' else ''), op, 'ab', (SIZE[s], 12))
sized('vgem', 'e754', 'abm', 'bhfgq')

# Whole numbers.
for n, op, s in (('va', 'e7f3', 'bhfgq'), ('vacc', 'e7f1', 'bhfgq'), ('vs', 'e7f7', 'bhfgq'), ('vscbi', 'e7f5', 'bhfgq'), ('vavg', 'e7f2', 'bhfgq'), ('vavgl', 'e7f0', 'bhfgq'),
                 ('vmx', 'e7ff', 'bhfgq'), ('vmxl', 'e7fd', 'bhfgq'), ('vmn', 'e7fe', 'bhfgq'), ('vmnl', 'e7fc', 'bhfgq'),
                 ('vmh', 'e7a3', 'bhfgq'), ('vmlh', 'e7a1', 'bhfgq'), ('vme', 'e7a6', 'bhfg'), ('vmle', 'e7a4', 'bhfg'), ('vmo', 'e7a7', 'bhfg'), ('vmlo', 'e7a5', 'bhfg'),
                 ('vgfm', 'e7b4', 'bhfg'), ('vsum', 'e764', 'bh'), ('vsumg', 'e765', 'hf'), ('vsumq', 'e767', 'fg'),
                 ('verllv', 'e773', 'bhfg'), ('veslv', 'e770', 'bhfg'), ('vesrav', 'e77a', 'bhfg'), ('vesrlv', 'e778', 'bhfg')):
    sized(n, op, 'abcm', s)
E('vml', 'e7a2', 'abcm')
for s in 'bhfgq': E('vml' + s + ('w' if s == 'h' else ''), 'e7a2', 'abc', (SIZE[s], 12))
for n, op, s in (('vmae', 'e7ae', 'bhfg'), ('vmale', 'e7ac', 'bhfg'), ('vmao', 'e7af', 'bhfg'), ('vmalo', 'e7ad', 'bhfg'), ('vmah', 'e7ab', 'bhfgq'), ('vmalh', 'e7a9', 'bhfgq'),
                 ('vgfma', 'e7bc', 'bhfg'), ('vac', 'e7bb', 'q'), ('vaccc', 'e7b9', 'q'), ('vsbi', 'e7bf', 'q'), ('vsbcbi', 'e7bd', 'q')):
    sized(n, op, 'abcdp', s, 'p')
E('vmal', 'e7aa', 'abcdp')
for s in 'bhfgq': E('vmal' + s + ('w' if s == 'h' else ''), 'e7aa', 'abcd', (SIZE[s], 24))
E('vmsl', 'e7b8', 'abcdpo'); E('vmslg', 'e7b8', 'abcdo', (3, 24))
for n, op in (('vd', 'e7b2'), ('vdl', 'e7b0'), ('vr', 'e7b3'), ('vrl', 'e7b1')):
    E(n, op, 'abcmn')
    for s in 'fgq': E(n + s, op, 'abcn', (SIZE[s], 12))
for n, op, s in (('vlc', 'e7de', 'bhfgq'), ('vlp', 'e7df', 'bhfgq'), ('vclz', 'e753', 'bhfgq'), ('vctz', 'e752', 'bhfgq'), ('vpopct', 'e750', 'bhfg'), ('vec', 'e7db', 'bhfgq'), ('vecl', 'e7d9', 'bhfgq')):
    sized(n, op, 'abm', s)
E('vcksm', 'e766', 'abc')
for n, op in (('vn', 'e768'), ('vnc', 'e769'), ('vo', 'e76a'), ('vno', 'e76b'), ('vnx', 'e76c'), ('vx', 'e76d'), ('vnn', 'e76e'), ('voc', 'e76f'),
              ('vsl', 'e774'), ('vslb', 'e775'), ('vsrl', 'e77c'), ('vsrlb', 'e77d'), ('vsra', 'e77e'), ('vsrab', 'e77f')): E(n, op, 'abc')
E('vnot', 'e76b', 'ae'); E('vtm', 'e7d8', 'ab')
for n, op in (('vesl', 'e730'), ('verll', 'e733'), ('vesrl', 'e738'), ('vesra', 'e73a')): sized(n, op, 'abSm', 'bhfg')
sized('verim', 'e772', 'abcim', 'bhfg')
for n, op in (('vsldb', 'e777'), ('vsld', 'e786'), ('vsrd', 'e787')): E(n, op, 'abci')
for n, op in (('vceq', 'e7f8'), ('vch', 'e7fb'), ('vchl', 'e7f9')):
    E(n, op, 'abcmo')
    for s in 'bhfgq': E(n + s, op, 'abc', (SIZE[s], 12)); E(n + s + 's', op, 'abc', (SIZE[s], 12), (1, 20))

# Strings.
for n, op, z in (('vfae', 'e782', 1), ('vfee', 'e780', 1), ('vfene', 'e781', 1), ('vistr', 'e75c', 0)):
    v = 'ab' if n == 'vistr' else 'abc'
    E(n, op, v + 'mO')
    for s in 'bhf':
        w = (SIZE[s], 12)
        # Only vfae has bits left there when the name says the rest.
        E(n + s, op, v + 'O', w)
        E(n + s + 's', op, v + ('O' if n == 'vfae' else ''), w, (1, 20))
        if z: E(n + 'z' + s, op, v + ('O' if n == 'vfae' else ''), w, (2, 20)); E(n + 'z' + s + 's', op, v + ('O' if n == 'vfae' else ''), w, (3, 20))
E('vstrc', 'e78a', 'abcdpO')
for s in 'bhf':
    for x, k in (('', 0), ('z', 2)):
        for y, q in (('', 0), ('s', 1)): E('vstrc' + x + s + y, 'e78a', 'abcdO', (SIZE[s], 24), (k | q, 20))
E('vstrs', 'e78b', 'abcdpO')
for s in 'bhf': E('vstrs' + s, 'e78b', 'abcdO', (SIZE[s], 24)); E('vstrsz' + s, 'e78b', 'abcd', (SIZE[s], 24), (2, 20))

# Floating point: v... for all elements, w... for the first one. The formats: 2, 3 and 4.
FP = (('sb', 2, 'v'), ('db', 3, 'v'), ('sb', 2, 'w'), ('db', 3, 'w'), ('xb', 4, 'w'))
def fps(n, op, form, fmt, single, *fixed):
    """n without its first letter; `fmt` and `single` are the places of the format and of the bit for one element"""
    for s, f, v in FP: E(v + n + s, op, form, (f, fmt), *([(8, single)] if v == 'w' else []), *fixed)
for n, op in (('fa', 'e7e3'), ('fs', 'e7e2'), ('fm', 'e7e7'), ('fd', 'e7e5')): E('v' + n, op, 'abcmn'); fps(n, op, 'abc', 12, 16)
for n, op in (('fma', 'e78f'), ('fms', 'e78e'), ('fnma', 'e79f'), ('fnms', 'e79e')): E('v' + n, op, 'abcdnp'); fps(n, op, 'abcd', 24, 16)
for n, op in (('fce', 'e7e8'), ('fch', 'e7eb'), ('fche', 'e7ea')):
    E('v' + n, op, 'abcmno')
    for c, q in (('', 0), ('s', 1)):
        for s, f, v in FP:
            E(v + n + s + c, op, 'abc', (f, 12), (8 if v == 'w' else 0, 16), (q, 20))
            E(v + 'fk' + n[2:] + s + c, op, 'abc', (f, 12), (12 if v == 'w' else 4, 16), (q, 20))
for n, op in (('fmin', 'e7ee'), ('fmax', 'e7ef')): E('v' + n, op, 'abcmno'); fps(n, op, 'abco', 12, 16)
E('vfsq', 'e7ce', 'abmn'); fps('fsq', 'e7ce', 'ab', 12, 16)
E('vfpso', 'e7cc', 'abmno'); fps('fpso', 'e7cc', 'abo', 12, 16)
for n, k in (('flc', 0), ('fln', 1), ('flp', 2)): fps(n, 'e7cc', 'ab', 12, 16, (k, 20))
E('vfi', 'e7c7', 'abmno'); fps('fi', 'e7c7', 'abno', 12, 16)
E('vftci', 'e74a', 'ablmn'); fps('ftci', 'e74a', 'abl', 12, 16)
for n, op in (('wfc', 'e7cb'), ('wfk', 'e7ca')):
    E(n, op, 'abmn')
    for s, f in (('sb', 2), ('db', 3), ('xb', 4)): E(n + s, op, 'ab', (f, 12))
for n, op, names in (('vcfps', 'e7c3', (('cdg', 3), ('cef', 2))), ('vcfpl', 'e7c1', (('cdlg', 3), ('celf', 2))), ('vcsfp', 'e7c2', (('cgd', 3), ('cfe', 2))), ('vclfp', 'e7c0', (('clgd', 3), ('clfe', 2)))):
    E(n, op, 'abmno')
    for m, f in names:
        if f == 3: E('v' + m, op, 'abmno')
        E('v' + m + 'b', op, 'abno', (f, 12)); E('w' + m + 'b', op, 'abno', (f, 12), (8, 16))
for n in ('vlde', 'vfll'): E(n, 'e7c4', 'abmn')
for n, f, q in (('vldeb', 2, 0), ('wldeb', 2, 8), ('vflls', 2, 0), ('wflls', 2, 8), ('wflld', 3, 8)): E(n, 'e7c4', 'ab', (f, 12), (q, 16))
for n in ('vled', 'vflr'): E(n, 'e7c5', 'abmno')
for n, f, q in (('vledb', 3, 0), ('wledb', 3, 8), ('vflrd', 3, 0), ('wflrd', 3, 8), ('wflrx', 4, 8)): E(n, 'e7c5', 'abno', (f, 12), (q, 16))
# The formats of neural networks.
for n, op in (('vclfnh', 'e656'), ('vclfnl', 'e65e'), ('vcfn', 'e65d'), ('vcnf', 'e655')): E(n, op, 'abmn')
E('vcrnf', 'e675', 'abcmn')

# Decimal numbers.
for n, op in (('vap', 'e671'), ('vsp', 'e673'), ('vmp', 'e678'), ('vmsp', 'e679'), ('vdp', 'e67a'), ('vrp', 'e67b'), ('vsdp', 'e67e'), ('vsrpr', 'e672'), ('vpkzr', 'e670')): E(n, op, 'abcjo')
for n, op in (('vpsop', 'e65b'), ('vsrp', 'e659')): E(n, op, 'abjgo')
E('vlip', 'e649', 'aum'); E('vcp', 'e677', 'bco'); E('vtp', 'e65f', 'b'); E('vtz', 'e67f', 'bcw')
E('vcvb', 'e650', 'AboN'); E('vcvbg', 'e652', 'AboN'); E('vcvbq', 'e64e', 'abo')
E('vcvd', 'e658', 'aBjo'); E('vcvdg', 'e65a', 'aBjo'); E('vcvdq', 'e64a', 'abjo')
E('vclzdp', 'e651', 'abo'); E('vupkzh', 'e654', 'abo'); E('vupkzl', 'e65c', 'abo')
E('vscshp', 'e67c', 'abc'); E('vcsph', 'e67d', 'abco'); E('vschp', 'e674', 'abcmo')
for n, f in (('vschsp', 2), ('vschdp', 3), ('vschxp', 4)): E(n, 'e674', 'abco', (f, 12))

# Hexadecimal floating point.
many('AB', 'aur:3e awr:2e axr:36 hdr:24 her:34 ledr:35 lrer:35 lrdr:25 mer:3c mder:3c mxr:26 mxdr:27 sur:3f swr:2f sxr:37')
many('AX', 'ae:7a au:7e aw:6e ce:79 de:7d me:7c mde:7c mxd:67 se:7b su:7f sw:6f ms:71')
many('qr', 'cxr:b369 dxr:b22d fidr:b37f fier:b377 fixr:b367 lcxr:b363 lder:b324 lexr:b366 lnxr:b361 lpxr:b360 ltxr:b362 lxdr:b325 lxer:b326 meer:b337 '
           'sqdr:b244 sqer:b245 sqxr:b336 thder:b358 thdr:b359 cdfr:b3b5 cdgr:b3c5 cefr:b3b4 cegr:b3c4 cxfr:b3b6 cxgr:b3c6')
many('qGr', 'cfdr:b3b9 cfer:b3b8 cfxr:b3ba cgdr:b3c9 cger:b3c8 cgxr:b3ca tbdr:b351 tbedr:b350')
many('Cqr', 'madr:b33e maer:b32e msdr:b33f mser:b32f mayr:b33a maylr:b338 mayhr:b33c myr:b33b myhr:b33d mylr:b339')
ends('AX', 'lde:ed24 lxd:ed25 lxe:ed26 mee:ed37 sqd:ed35 sqe:ed34')
ends('DAX', 'mad:ed3e mae:ed2e msd:ed3f mse:ed2f may:ed3a mayh:ed3c mayl:ed38 my:ed3b myh:ed3d myl:ed39')

# Decimal floating point.
many('qr', 'cdtr:b3e4 cxtr:b3ec kdtr:b3e0 kxtr:b3e8 ltdtr:b3d6 ltxtr:b3de cedtr:b3f4 cextr:b3fc eedtr:b3e5 eextr:b3ed esdtr:b3e7 esxtr:b3ef cdgtr:b3f1 cxgtr:b3f9 '
           'cdstr:b3f3 cxstr:b3fb cdutr:b3f2 cxutr:b3fa cudtr:b3e2 cuxtr:b3ea')
many('qGr', 'cgdtr:b3e1 cgxtr:b3e9'); many('qGrP', 'cgdtra:b3e1 cgxtra:b3e9')
many('qGrp', 'cfdtr:b941 cfxtr:b949 clfdtr:b943 clfxtr:b94b clgdtr:b942 clgxtr:b94a cdftr:b951 cxftr:b959 cdlftr:b953 cxlftr:b95b cdlgtr:b952 cxlgtr:b95a cdgtra:b3f1 cxgtra:b3f9 '
             'fidtr:b3d7 fixtr:b3df ledtr:b3d5 ldxtr:b3dd')
many('qrp', 'ldetr:b3d4 lxdtr:b3dc csdtr:b3e3 csxtr:b3eb')
many('qrC', 'adtr:b3d2 axtr:b3da sdtr:b3d3 sxtr:b3db mdtr:b3d0 mxtr:b3d8 ddtr:b3d1 dxtr:b3d9')
many('qrCp', 'adtra:b3d2 axtra:b3da sdtra:b3d3 sxtra:b3db mdtra:b3d0 mxtra:b3d8 ddtra:b3d1 dxtra:b3d9')
many('qCrp', 'qadtr:b3f5 qaxtr:b3fd rrdtr:b3f7 rrxtr:b3ff'); many('qCr', 'iedtr:b3f6 iextr:b3fe')
ends('AX', 'tdcet:ed50 tdget:ed51 tdcdt:ed54 tdgdt:ed55 tdcxt:ed58 tdgxt:ed59'); ends('DAX', 'sldt:ed40 srdt:ed41 slxt:ed48 srxt:ed49')
for x in 'cpdt:edac cpxt:edad cdpt:edae cxpt:edaf cdzt:edaa cxzt:edab czdt:eda8 czxt:eda9'.split(): E(*x.split(':'), 'DUF')

# Whole numbers and addresses.
many('qr', 'chhr:b9cd chlr:b9dd clhhr:b9cf clhlr:b9df clzg:b968 ctzg:b969'); many('qrC', 'bdepg:b96d bextg:b96c'); many('qy', 'notr:b976 notgr:b966')
E('chf', 'e3cd', 'AL'); E('clhf', 'e3cf', 'AL'); E('lfhat', 'e3c8', 'AL'); E('llgfat', 'e39d', 'AL'); E('llgtat', 'e39c', 'AL'); E('lgg', 'e34c', 'AL'); E('llgfsg', 'e348', 'AL')
E('lgsc', 'e34d', 'AL'); E('stgsc', 'e349', 'AL')
for k, s in enumerate('bhfgq'): E('lxa' + s, 'e36%d' % (2 * k), 'AL'); E('llxa' + s, 'e36%d' % (2 * k + 1), 'AL')
E('risbgz', 'ec55', 'ABz'); E('risbgnz', 'ec59', 'ABz')
many('ASY', 'cal:c806 calg:c807 calgf:c80f'); many('SYA', 'csst:c802 ectg:c801 mvcos:c800'); many('ASY', 'lpd:c804 lpdg:c805')
# Registers of floating point, with the bytes the other way round.
E('lerv', 'e604', 'aX', (6, 12)); E('ldrv', 'e604', 'aX', (3, 12)); E('sterv', 'e60b', 'aX'); E('stdrv', 'e60a', 'aX')

# Compare and branch, with the condition in the name too.
COND = dict(h=2, nle=2, l=4, nhe=4, ne=6, lh=6, e=8, nlh=8, he=10, nl=10, le=12, nh=12)
for n, op, a, b in (('crb', 'ecf6', 'AB', 'S'), ('cgrb', 'ece4', 'AB', 'S'), ('clrb', 'ecf7', 'AB', 'S'), ('clgrb', 'ece5', 'AB', 'S')):
    E(n, op, a + 'm' + b)
    for c, m in COND.items(): E(n + c, op, a + b, (m, 12))
for n, op, k in (('cib', 'ecfe', 'k'), ('cgib', 'ecfc', 'k'), ('clib', 'ecff', 'K'), ('clgib', 'ecfd', 'K')):
    E(n, op, 'A' + k + 'RS')
    for c, m in COND.items(): E(n + c, op, 'A' + k + 'S', (m, 32))
E('bic', 'e347', 'QL'); E('bi', 'e347', 'L', (15, 36))
for c, m in dict(o=1, h=2, p=2, nle=3, l=4, m=4, nhe=5, lh=6, ne=7, nz=7, e=8, z=8, nlh=9, he=10, nl=11, nm=11, le=12, nh=13, np=13, no=14).items(): E('bi' + c, 'e347', 'L', (m, 36))
many('QJS', 'bpp:c7')

# Operating systems.
many('qr', 'bakr:b240 bsa:b25a bsg:b258 cmpsc:b263 csp:b250 cspg:b98a ecctr:b2e4 ecpga:b2ed epctr:b2e5 ereg:b249 eregg:b90e esta:b24a irbm:b9ac ivsk:b223 mvpg:b254 pfmf:b9af pgin:b22e pgout:b22f '
           'ppno:b93c prno:b93c pt:b228 pti:b99e rrbm:b9ae scctr:b2e0 spctr:b2e1 sortl:b938 sturg:b925 tar:b24c tb:b22c tpei:b9a1 tre:b2a5 kdsa:b93a')
many('qrH', 'sske:b22b trte:b9bf trtre:b9bd'); many('qrG', 'ppa:b2e8'); many('qr', 'niai:b2fa')
many('q', 'etnd:b2ec esea:b99d msta:b247 ptf:b9a2 sfasr:b385 ssair:b99f')
many('qrC', 'dfltcc:b939'); many('qrEP', 'ipte:b221'); many('qCrP', 'crdte:b98f idte:b98e rdp:b98b'); many('qCrp', 'lptea:b9aa')
many('AX', 'lra:b1'); E('lrag', 'e303', 'AL'); E('lray', 'e313', 'AL'); many('ABS', 'diag:83'); E('pfcr', 'eb16', 'ABT')
many('S', 'cfc:b21a lbear:b200 lcctl:b284 lfas:b2bd lpctl:b285 lpp:b280 lsctl:b287 pc:b218 qctri:b28e qpaci:b28f qsi:b286 rp:b277 sie:b214 siga:b274 stbear:b201 tpi:b236 trap4:b2ff')
many('', 'nnpa:b93b palb:b248 pckmo:b928 pfpo:010a rchp:b23b sal:b237 schm:b23c tam:010b'); many('A', 'spm:04')
many('ABSY', 'lmd:ef'); many('ASBY', 'plo:ee'); many('ZYB', 'mvck:d9 mvcp:da mvcs:db'); many('SV', 'pka:e9 pku:e1'); many('UY', 'unpku:e2')
many('IYR', 'srp:f0'); E('tp', 'ebc0', 'I')

if __name__ == '__main__':
    T.sort()
    out = '''//! The vector facility of z/Architecture: whole and decimal numbers, floating point, strings. And what
//! the table in s390x.sig lacks.
//!
//! Made by tools/gen_s390x_table.py, which holds it as the manual writes it. Change the script, not
//! this file.

/// `form`: one letter for each operand, see s390x_more.sig. `word`: the 48 bits without operands.
pub const Row = struct { name: []const u8, form: []const u8, word: u64 };

/// Sorted by name; each has one form.
pub const rows = [_]Row{
'''
    for n, f, w in T: out += f'    .{{ .name = "{n}", .form = "{f}", .word = 0x{w:012x} }},\n'
    open(sys.argv[1], 'w', newline='\n').write(out + '};\n')
    print(len(T), 'rows')
