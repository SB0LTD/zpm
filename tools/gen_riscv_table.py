#!/usr/bin/env python3
"""Writes src/assembler/riscv_table.sig: the instructions of RISC-V beyond the base, as in the manual.

    python tools/gen_riscv_table.py src/assembler/riscv_table.sig

One letter is one operand, in the order of the assembly; riscv_more.sig has their meaning:
    d s t r   general registers: rd, rs1, rs2, rs3      D S T R   the same of floating point
    m  a rounding, may be left out    0 1  the text of a constant rounding, may be left out
    V U W   vector registers: vd (or vs3), vs2, vs1     v  ", v0.t", may be left out    z  "v0"
    i  5 bits with a sign, u without; h: 6 bits without a sign, bit 5 in bit 26
    a  (rs1)   o  12 bits of offset and (rs1), p the same with zeros in the lower five
    x  a shift of 5 or 6 bits    y  a shift of 5 bits   k 4 bits at 20   b 2 bits at 30
    e  the type of vsetvli, E of vsetivli    f  the constant of fli    l  20 bits of lui
    *  one register of floating point for rs1 and rs2, # a vector register for vs1 and vs2, & also for vd
    I J  a number less 1 as i; J may not be 0      G  vmsge.vx, which is more than one instruction
"""
import sys

T = []


def E(n, f, w, only=''):
    """only: 6 RV64, 3 RV32"""
    T.append((n, f, w, only))


def op(f3, f7): return 0x33 | f3 << 12 | f7 << 25
def opw(f3, f7): return 0x3b | f3 << 12 | f7 << 25
def fp(f7, f3=0, rs2=0): return 0x53 | f7 << 25 | f3 << 12 | rs2 << 20


# Zba, Zbb, Zbc, Zbs. X: the third operand can be a number, with the word of the shift after it
for n, a, w in (('sh1add', op(2, 16), ''), ('sh2add', op(4, 16), ''), ('sh3add', op(6, 16), ''), ('add.uw', opw(0, 4), '6'), ('sh1add.uw', opw(2, 16), '6'), ('sh2add.uw', opw(4, 16), '6'), ('sh3add.uw', opw(6, 16), '6'),
                ('andn', op(7, 32), ''), ('orn', op(6, 32), ''), ('xnor', op(4, 32), ''), ('max', op(6, 5), ''), ('maxu', op(7, 5), ''), ('min', op(4, 5), ''), ('minu', op(5, 5), ''),
                ('rol', op(1, 48), ''), ('rolw', opw(1, 48), '6'), ('clmul', op(1, 5), ''), ('clmulr', op(2, 5), ''), ('clmulh', op(3, 5), ''),
                ('pack', op(4, 4), ''), ('packh', op(7, 4), ''), ('packw', opw(4, 4), '6'), ('xperm4', op(2, 20), ''), ('xperm8', op(4, 20), ''), ('czero.eqz', op(5, 7), ''), ('czero.nez', op(7, 7), '')):
    E(n, 'dst', a, w)
for n, a, i in (('ror', op(5, 48), 0x60005013), ('bclr', op(1, 36), 0x48001013), ('bext', op(5, 36), 0x48005013), ('binv', op(1, 52), 0x68001013), ('bset', op(1, 20), 0x28001013)):
    E(n, 'dst', a); E(n, 'dsx', i); E(n + 'i', 'dsx', i)
E('rorw', 'dst', opw(5, 48), '6'); E('rorw', 'dsy', 0x6000501b, '6'); E('roriw', 'dsy', 0x6000501b, '6'); E('slli.uw', 'dsx', 0x0800101b, '6')
for n, w, o in (('clz', 0x60001013, ''), ('ctz', 0x60101013, ''), ('cpop', 0x60201013, ''), ('clzw', 0x6000101b, '6'), ('ctzw', 0x6010101b, '6'), ('cpopw', 0x6020101b, '6'), ('orc.b', 0x28705013, ''),
                ('rev8', 0x6b805013, '6'), ('rev8', 0x69805013, '3'), ('brev8', 0x68705013, ''), ('zip', 0x08f01013, '3'), ('unzip', 0x08f05013, '3')):
    E(n, 'ds', w, o)
# Zk
for n, w, o in (('aes64ds', op(0, 29), '6'), ('aes64dsm', op(0, 31), '6'), ('aes64es', op(0, 25), '6'), ('aes64esm', op(0, 27), '6'), ('aes64ks2', op(0, 63), '6'),
                ('sha512sig0h', op(0, 46), '3'), ('sha512sig0l', op(0, 42), '3'), ('sha512sig1h', op(0, 47), '3'), ('sha512sig1l', op(0, 43), '3'), ('sha512sum0r', op(0, 40), '3'), ('sha512sum1r', op(0, 41), '3')):
    E(n, 'dst', w, o)
E('aes64ks1i', 'dsk', 0x31001013, '6'); E('aes64im', 'ds', 0x30001013, '6')
for n, f7, o in (('aes32dsi', 21, '3'), ('aes32dsmi', 23, '3'), ('aes32esi', 17, '3'), ('aes32esmi', 19, '3'), ('sm4ed', 24, ''), ('sm4ks', 26, '')):
    E(n, 'dstb', op(0, f7), o)
for i, (n, o) in enumerate((('sha256sum0', ''), ('sha256sum1', ''), ('sha256sig0', ''), ('sha256sig1', ''), ('sha512sum0', '6'), ('sha512sum1', '6'), ('sha512sig0', '6'), ('sha512sig1', '6'), ('sm3p0', ''), ('sm3p1', ''))):
    E(n, 'ds', 0x10001013 | i << 20, o)

# floating point of 16 and 128 bits, Zfa
for t, q, x in (('h', 2, '1'), ('q', 3, '4')):
    for n, f7, f in (('fadd', 0, 'm'), ('fsub', 4, 'm'), ('fmul', 8, 'm'), ('fdiv', 12, 'm')):
        E(f'{n}.{t}', 'DSTm', fp(f7 | q))
    E(f'fsqrt.{t}', 'DSm', fp(0x2c | q))
    for n, f7, f3 in (('fsgnj', 0x10, 0), ('fsgnjn', 0x10, 1), ('fsgnjx', 0x10, 2), ('fmin', 0x14, 0), ('fmax', 0x14, 1)):
        E(f'{n}.{t}', 'DST', fp(f7 | q, f3))
    for n, f3 in (('fmv', 0), ('fneg', 1), ('fabs', 2)):
        E(f'{n}.{t}', 'D*', fp(0x10 | q, f3))
    for n, f3 in (('feq', 2), ('flt', 1), ('fle', 0)):
        E(f'{n}.{t}', 'dST', fp(0x50 | q, f3))
    E(f'fclass.{t}', 'dS', fp(0x70 | q, 1))
    for n, o in (('fmadd', 0x43), ('fmsub', 0x47), ('fnmsub', 0x4b), ('fnmadd', 0x4f)):
        E(f'{n}.{t}', 'DSTRm', o | q << 25)
    for i, w in enumerate(('w', 'wu', 'l', 'lu')):
        E(f'fcvt.{w}.{t}', 'dSm', fp(0x60 | q, 0, i), '6' if i > 1 else ''); E(f'fcvt.{t}.{w}', 'Dsm' if t == 'h' else 'Ds0', fp(0x68 | q, 0, i), '6' if i > 1 else '')
    E(f'fl{t}', 'Do', 0x07 | int(x) << 12); E(f'fs{t}', 'To', 0x27 | int(x) << 12)
E('fmv.x.h', 'dS', fp(0x72)); E('fmv.h.x', 'Ds', fp(0x7a))
for n, w, f in (('fcvt.s.h', fp(0x20, 0, 2), 'DS0'), ('fcvt.h.s', fp(0x22, 0, 0), 'DSm'), ('fcvt.d.h', fp(0x21, 0, 2), 'DS0'), ('fcvt.h.d', fp(0x22, 0, 1), 'DSm'), ('fcvt.bf16.s', fp(0x22, 0, 8), 'DSm'), ('fcvt.s.bf16', fp(0x20, 0, 6), 'DS0'),
                ('fcvt.s.q', fp(0x20, 0, 3), 'DSm'), ('fcvt.d.q', fp(0x21, 0, 3), 'DSm'), ('fcvt.q.s', fp(0x23, 0, 0), 'DS0'), ('fcvt.q.d', fp(0x23, 0, 1), 'DS0')):
    E(n, f, w)
for i, t in enumerate('sdhq'):
    E(f'fli.{t}', 'Df', fp(0x78 | i, 0, 1)); E(f'fminm.{t}', 'DST', fp(0x14 | i, 2)); E(f'fmaxm.{t}', 'DST', fp(0x14 | i, 3)); E(f'fround.{t}', 'DSm', fp(0x20 | i, 0, 4)); E(f'froundnx.{t}', 'DSm', fp(0x20 | i, 0, 5))
    E(f'fleq.{t}', 'dST', fp(0x50 | i, 4)); E(f'fltq.{t}', 'dST', fp(0x50 | i, 5)); E(f'fgeq.{t}', 'dTS', fp(0x50 | i, 4)); E(f'fgtq.{t}', 'dTS', fp(0x50 | i, 5))
    E(f'fgt.{t}', 'dTS', fp(0x50 | i, 1)); E(f'fge.{t}', 'dTS', fp(0x50 | i, 0))
E('fcvtmod.w.d', 'dS1', fp(0x61, 0, 8)); E('fmvh.x.d', 'dS', fp(0x71, 0, 1), '3'); E('fmvp.d.x', 'Dst', fp(0x59), '3'); E('fmvh.x.q', 'dS', fp(0x73, 0, 1), '6'); E('fmvp.q.x', 'Dst', fp(0x5b), '6')

# caches, waiting, address translation, hypervisor
for n, w in (('cbo.inval', 0x200f), ('cbo.clean', 0x10200f), ('cbo.flush', 0x20200f), ('cbo.zero', 0x40200f)): E(n, 'a', w)
for n, w in (('prefetch.i', 0x6013), ('prefetch.r', 0x106013), ('prefetch.w', 0x306013)): E(n, 'p', w)
for n, w in (('wrs.nto', 0x00d00073), ('wrs.sto', 0x01d00073), ('sfence.w.inval', 0x18000073), ('sfence.inval.ir', 0x18100073), ('mnret', 0x70200073), ('dret', 0x7b200073), ('ntl.p1', 0x00200033), ('ntl.pall', 0x00300033), ('ntl.s1', 0x00400033), ('ntl.all', 0x00500033)): E(n, '', w)
for n, w in (('hfence.vvma', 0x22000073), ('hfence.gvma', 0x62000073)):
    E(n, '', w); E(n, 's', w); E(n, 'st', w)
for n, w in (('hinval.vvma', 0x26000073), ('hinval.gvma', 0x66000073), ('sinval.vma', 0x16000073)): E(n, 'st', w)
for n, w, o in (('b', 0x600, ''), ('bu', 0x601, ''), ('h', 0x640, ''), ('hu', 0x641, ''), ('w', 0x680, ''), ('wu', 0x681, '6'), ('d', 0x6c0, '6')): E('hlv.' + n, 'da', w << 20 | 0x4073, o)
E('hlvx.hu', 'da', 0x64304073); E('hlvx.wu', 'da', 0x68304073)
for n, w, o in (('b', 0x62, ''), ('h', 0x66, ''), ('w', 0x6a, ''), ('d', 0x6e, '6')): E('hsv.' + n, 'ta', w << 24 | 0x4073, o)
for n, w in (('rdcycleh', 0xc80), ('rdtimeh', 0xc81), ('rdinstreth', 0xc82)): E(n, 'd', w << 20 | 0x2073, '3')

for i in range(32): E(f'mop.r.{i}', 'ds', 0x81c04073 | (i >> 4) << 30 | (i >> 2 & 3) << 26 | (i & 3) << 20)
for i in range(8): E(f'mop.rr.{i}', 'dst', 0x82004073 | (i >> 2) << 30 | (i & 3) << 26)
E('sspush', 't', 0xce004073); E('sspopchk', 's', 0xcdc04073); E('ssrdp', 'd', 0xcdc04073); E('lpad', 'l', 0x17)
for i, x in enumerate('bhwd'):
    o = '6' if x == 'd' else ''
    for n, b in (('aq', 2), ('aqrl', 3)): E(f'l{x}.{n}', 'da', 0x3000002f | b << 25 | i << 12, o)
    for n, b in (('rl', 1), ('aqrl', 3)): E(f's{x}.{n}', 'ta', 0x3800002f | b << 25 | i << 12, o)
# short names, and what the base has no instruction for: H, two shifts: the bits
# that are left, and 0x100 with a sign
E('sgt', 'dts', op(2, 0)); E('sgtu', 'dts', op(3, 0)); E('vt.maskc', 'dst', 0x607b, '6'); E('vt.maskcn', 'dst', 0x707b, '6'); E('sctrclr', '', 0x10400073)
E('sext.b', 'H', 0x108); E('sext.h', 'H', 0x110); E('zext.h', 'H', 0x10); E('zext.w', 'H', 0x20, '6')

# ---------------------------------------------------------------- vectors
VV, FVV, MVV, VI, VX, VF, MVX = range(7)
FORM = {'vv': VV, 'vx': VX, 'vi': VI}


def ve(f6, f3, vs1=0, vs2=0): return 0x02000057 | f6 << 26 | f3 << 12 | vs1 << 15 | vs2 << 20


def ints(n, f6, forms, f='v', signed=True):
    for k in forms.split():
        E(f'{n}.{k}', 'VU' + {'vv': 'W', 'vx': 's', 'vi': 'i' if signed else 'u', 'wv': 'W', 'wx': 's', 'wi': 'u'}[k] + f, ve(f6, {'v': VV, 'x': VX, 'i': VI}[k[1]]))


for n, f6, k, s in (('vadd', 0, 'vv vx vi', 1), ('vsub', 2, 'vv vx', 1), ('vrsub', 3, 'vx vi', 1), ('vminu', 4, 'vv vx', 1), ('vmin', 5, 'vv vx', 1), ('vmaxu', 6, 'vv vx', 1), ('vmax', 7, 'vv vx', 1),
                    ('vand', 9, 'vv vx vi', 1), ('vor', 10, 'vv vx vi', 1), ('vxor', 11, 'vv vx vi', 1), ('vrgather', 12, 'vv vx vi', 0), ('vrgatherei16', 14, 'vv', 1), ('vslideup', 14, 'vx vi', 0), ('vslidedown', 15, 'vx vi', 0),
                    ('vmseq', 24, 'vv vx vi', 1), ('vmsne', 25, 'vv vx vi', 1), ('vmsltu', 26, 'vv vx', 1), ('vmslt', 27, 'vv vx', 1), ('vmsleu', 28, 'vv vx vi', 1), ('vmsle', 29, 'vv vx vi', 1), ('vmsgtu', 30, 'vx vi', 1), ('vmsgt', 31, 'vx vi', 1),
                    ('vsaddu', 32, 'vv vx vi', 1), ('vsadd', 33, 'vv vx vi', 1), ('vssubu', 34, 'vv vx', 1), ('vssub', 35, 'vv vx', 1), ('vsll', 37, 'vv vx vi', 0), ('vsmul', 39, 'vv vx', 1), ('vsrl', 40, 'vv vx vi', 0), ('vsra', 41, 'vv vx vi', 0),
                    ('vssrl', 42, 'vv vx vi', 0), ('vssra', 43, 'vv vx vi', 0), ('vnsrl', 44, 'wv wx wi', 0), ('vnsra', 45, 'wv wx wi', 0), ('vnclipu', 46, 'wv wx wi', 0), ('vnclip', 47, 'wv wx wi', 0),
                    ('vandn', 1, 'vv vx', 1), ('vrol', 21, 'vv vx', 1), ('vror', 20, 'vv vx', 1), ('vwsll', 53, 'vv vx vi', 0)):
    ints(n, f6, k, signed=bool(s))
E('vror.vi', 'VUhv', ve(20, VI))
E('vwredsumu.vs', 'VUWv', ve(48, VV)); E('vwredsum.vs', 'VUWv', ve(49, VV))
for n, f6 in (('vadc', 16), ('vmadc', 17), ('vsbc', 18), ('vmsbc', 19)):
    for k, x, f3 in (('v', 'W', VV), ('x', 's', VX), ('i', 'i', VI)):
        if k == 'i' and 'sbc' in n: continue
        E(f'{n}.v{k}m', f'VU{x}z', ve(f6, f3) & ~0x02000000)
        if n[1] == 'm': E(f'{n}.v{k}', f'VU{x}', ve(f6, f3))
for k, x, f3 in (('v', 'W', VV), ('x', 's', VX), ('i', 'i', VI)):
    E(f'vmerge.v{k}m', f'VU{x}z', ve(23, f3) & ~0x02000000); E(f'vmv.v.{k}', f'V{x}', ve(23, f3))
for i, k in enumerate((1, 2, 4, 8)): E(f'vmv{k}r.v', 'VU', ve(39, VI, k - 1))
for n, f6 in (('vredsum', 0), ('vredand', 1), ('vredor', 2), ('vredxor', 3), ('vredminu', 4), ('vredmin', 5), ('vredmaxu', 6), ('vredmax', 7)): E(n + '.vs', 'VUWv', ve(f6, MVV))
for n, f6 in (('vaaddu', 8), ('vaadd', 9), ('vasubu', 10), ('vasub', 11), ('vdivu', 32), ('vdiv', 33), ('vremu', 34), ('vrem', 35), ('vmulhu', 36), ('vmul', 37), ('vmulhsu', 38), ('vmulh', 39),
              ('vwaddu', 48), ('vwadd', 49), ('vwsubu', 50), ('vwsub', 51), ('vwmulu', 56), ('vwmulsu', 58), ('vwmul', 59), ('vclmul', 12), ('vclmulh', 13)):
    E(n + '.vv', 'VUWv', ve(f6, MVV)); E(n + '.vx', 'VUsv', ve(f6, MVX))
for n, f6 in (('vwaddu', 52), ('vwadd', 53), ('vwsubu', 54), ('vwsub', 55)): E(n + '.wv', 'VUWv', ve(f6, MVV)); E(n + '.wx', 'VUsv', ve(f6, MVX))
for n, f6 in (('vmadd', 41), ('vnmsub', 43), ('vmacc', 45), ('vnmsac', 47), ('vwmaccu', 60), ('vwmacc', 61), ('vwmaccsu', 63)): E(n + '.vv', 'VWUv', ve(f6, MVV)); E(n + '.vx', 'VsUv', ve(f6, MVX))
E('vwmaccus.vx', 'VsUv', ve(62, MVX))
E('vslide1up.vx', 'VUsv', ve(14, MVX)); E('vslide1down.vx', 'VUsv', ve(15, MVX)); E('vcompress.vm', 'VUW', ve(23, MVV))
E('vmv.x.s', 'dU', ve(16, MVV)); E('vcpop.m', 'dUv', ve(16, MVV, 16)); E('vfirst.m', 'dUv', ve(16, MVV, 17)); E('vpopc.m', 'dUv', ve(16, MVV, 16)); E('vmv.s.x', 'Vs', ve(16, MVX))
for n, i in (('vzext.vf8', 2), ('vsext.vf8', 3), ('vzext.vf4', 4), ('vsext.vf4', 5), ('vzext.vf2', 6), ('vsext.vf2', 7), ('vbrev8.v', 8), ('vrev8.v', 9), ('vbrev.v', 10), ('vclz.v', 12), ('vctz.v', 13), ('vcpop.v', 14)): E(n, 'VUv', ve(18, MVV, i))
for n, i in (('vmsbf', 1), ('vmsof', 2), ('vmsif', 3), ('viota', 16)): E(n + '.m', 'VUv', ve(20, MVV, i))
E('vid.v', 'Vv', ve(20, MVV, 17))
for i, n in enumerate(('vmandn', 'vmand', 'vmor', 'vmxor', 'vmorn', 'vmnand', 'vmnor', 'vmxnor')): E(n + '.mm', 'VUW', ve(24 + i, MVV))
E('vmandnot.mm', 'VUW', ve(24, MVV)); E('vmornot.mm', 'VUW', ve(28, MVV))
# floating point
for n, f6, k in (('vfadd', 0, 'vv vf'), ('vfsub', 2, 'vv vf'), ('vfmin', 4, 'vv vf'), ('vfmax', 6, 'vv vf'), ('vfsgnj', 8, 'vv vf'), ('vfsgnjn', 9, 'vv vf'), ('vfsgnjx', 10, 'vv vf'), ('vfslide1up', 14, 'vf'), ('vfslide1down', 15, 'vf'),
                 ('vmfeq', 24, 'vv vf'), ('vmfle', 25, 'vv vf'), ('vmflt', 27, 'vv vf'), ('vmfne', 28, 'vv vf'), ('vmfgt', 29, 'vf'), ('vmfge', 31, 'vf'), ('vfdiv', 32, 'vv vf'), ('vfrdiv', 33, 'vf'), ('vfmul', 36, 'vv vf'), ('vfrsub', 39, 'vf'),
                 ('vfwadd', 48, 'vv vf'), ('vfwsub', 50, 'vv vf'), ('vfwadd', 52, 'wv wf'), ('vfwsub', 54, 'wv wf'), ('vfwmul', 56, 'vv vf')):
    for x in k.split(): E(f'{n}.{x}', 'VU' + ('W' if x[1] == 'v' else 'S') + 'v', ve(f6, FVV if x[1] == 'v' else VF))
for n, f6 in (('vfmadd', 40), ('vfnmadd', 41), ('vfmsub', 42), ('vfnmsub', 43), ('vfmacc', 44), ('vfnmacc', 45), ('vfmsac', 46), ('vfnmsac', 47), ('vfwmaccbf16', 59), ('vfwmacc', 60), ('vfwnmacc', 61), ('vfwmsac', 62), ('vfwnmsac', 63)):
    E(n + '.vv', 'VWUv', ve(f6, FVV)); E(n + '.vf', 'VSUv', ve(f6, VF))
for n, f6 in (('vfredusum', 1), ('vfredsum', 1), ('vfredosum', 3), ('vfredmin', 5), ('vfredmax', 7), ('vfwredusum', 49), ('vfwredsum', 49), ('vfwredosum', 51)): E(n + '.vs', 'VUWv', ve(f6, FVV))
E('vfmerge.vfm', 'VUSz', ve(23, VF) & ~0x02000000); E('vfmv.v.f', 'VS', ve(23, VF)); E('vfmv.f.s', 'DU', ve(16, FVV)); E('vfmv.s.f', 'VS', ve(16, VF))
for n, i in (('vfcvt.xu.f.v', 0), ('vfcvt.x.f.v', 1), ('vfcvt.f.xu.v', 2), ('vfcvt.f.x.v', 3), ('vfcvt.rtz.xu.f.v', 6), ('vfcvt.rtz.x.f.v', 7), ('vfwcvt.xu.f.v', 8), ('vfwcvt.x.f.v', 9), ('vfwcvt.f.xu.v', 10), ('vfwcvt.f.x.v', 11), ('vfwcvt.f.f.v', 12), ('vfwcvtbf16.f.f.v', 13),
             ('vfwcvt.rtz.xu.f.v', 14), ('vfwcvt.rtz.x.f.v', 15), ('vfncvt.xu.f.w', 16), ('vfncvt.x.f.w', 17), ('vfncvt.f.xu.w', 18), ('vfncvt.f.x.w', 19), ('vfncvt.f.f.w', 20), ('vfncvt.rod.f.f.w', 21), ('vfncvt.rtz.xu.f.w', 22), ('vfncvt.rtz.x.f.w', 23), ('vfncvtbf16.f.f.w', 29)): E(n, 'VUv', ve(18, FVV, i))
for n, i in (('vfsqrt.v', 0), ('vfrsqrt7.v', 4), ('vfrec7.v', 5), ('vfclass.v', 16)): E(n, 'VUv', ve(19, FVV, i))
# loads and stores: nf in bits 31 to 29, mop in 27 and 26, the width in 14 to 12
W = {8: 0, 16: 5, 32: 6, 64: 7}
for eew, w in W.items():
    for st, o, k in ((0, 0x07, 'l'), (1, 0x27, 's')):
        for nf in range(1, 9):
            b = 0x02000000 | o | w << 12 | (nf - 1) << 29; s = '' if nf == 1 else f'seg{nf}'
            E(f'v{k}{s}e{eew}.v', 'Vav', b)
            if not st: E(f'v{k}{s}e{eew}ff.v', 'Vav', b | 16 << 20)
            E(f'v{k}s{s}e{eew}.v', 'Vatv', b | 2 << 26)
            for m, q in (('u', 1), ('o', 3)): E(f'v{k}{m}x{s}ei{eew}.v', 'VaUv', b | q << 26, '6' if eew == 64 else '')
            if not st and nf in (1, 2, 4, 8): E(f'vl{nf}re{eew}.v', 'Va', b | 8 << 20)
for nf in (1, 2, 4, 8):
    E(f'vs{nf}r.v', 'Va', 0x02000027 | (nf - 1) << 29 | 8 << 20); E(f'vl{nf}r.v', 'Va', 0x02000007 | (nf - 1) << 29 | 8 << 20)
for n in ('m', 'e1'): E(f'vl{n}.v', 'Va', 0x02000007 | 11 << 20); E(f'vs{n}.v', 'Va', 0x02000027 | 11 << 20)
E('vsetvli', 'dse', 0x7057); E('vsetivli', 'duE', 0xc0007057); E('vsetvl', 'dst', 0x80007057)
# short names
E('vneg.v', 'VUv', ve(3, VX)); E('vnot.v', 'VUv', ve(11, VI, 31)); E('vwcvt.x.x.v', 'VUv', ve(49, MVX)); E('vwcvtu.x.x.v', 'VUv', ve(48, MVX)); E('vncvt.x.x.w', 'VUv', ve(44, VX))
for n, f6 in (('vmsltu', 26), ('vmslt', 27), ('vmsleu', 28), ('vmsle', 29)): E(n.replace('l', 'g') + '.vv', 'VWUv', ve(f6, VV))
E('vmfgt.vv', 'VWUv', ve(27, FVV)); E('vmfge.vv', 'VWUv', ve(25, FVV)); E('vfneg.v', 'V#v', ve(9, FVV)); E('vfabs.v', 'V#v', ve(10, FVV))
E('vmmv.m', 'V#', ve(25, MVV)); E('vmcpy.m', 'V#', ve(25, MVV)); E('vmnot.m', 'V#', ve(29, MVV)); E('vmclr.m', '&', ve(27, MVV)); E('vmset.m', '&', ve(31, MVV))
# number minus one: I, J
for n, f6, x in (('vmslt.vi', 29, 'I'), ('vmsltu.vi', 28, 'J'), ('vmsge.vi', 31, 'I'), ('vmsgeu.vi', 30, 'J')): E(n, f'VU{x}v', ve(f6, VI))
E('vmsge.vx', 'G', ve(27, VX)); E('vmsgeu.vx', 'G', ve(26, VX))
for n, f6, k in (('vqdotu', 40, 'vx'), ('vqdot', 44, 'vx'), ('vqdotsu', 42, 'vx'), ('vqdotus', 46, 'x')):
    if 'v' in k: E(n + '.vv', 'VUWv', ve(f6, MVV))
    E(n + '.vx', 'VUsv', ve(f6, MVX))
# codes
def vk(f6, vs1=0): return 0x02002077 | f6 << 26 | vs1 << 15
for n, i in (('vaesdm', 0), ('vaesdf', 1), ('vaesem', 2), ('vaesef', 3), ('vsm4r', 16)): E(n + '.vv', 'VU', vk(40, i)); E(n + '.vs', 'VU', vk(41, i))
E('vaesz.vs', 'VU', vk(41, 7)); E('vgmul.vv', 'VU', vk(40, 17)); E('vaeskf1.vi', 'VUu', vk(34)); E('vaeskf2.vi', 'VUu', vk(42)); E('vsm4k.vi', 'VUu', vk(33)); E('vsm3c.vi', 'VUu', vk(43))
for n, f6 in (('vsha2ms', 45), ('vsha2ch', 46), ('vsha2cl', 47), ('vsm3me', 32), ('vghsh', 44)): E(n + '.vv', 'VUW', vk(f6))
E('vghsh.vs', 'VUW', vk(35)); E('vgmul.vs', 'VU', vk(41, 17))

# control and status registers
CSR = dict(
    fflags = 1, frm = 2, fcsr = 3, vstart = 8, vxsat = 9, vxrm = 0xa, vcsr = 0xf, seed = 0x15, jvt = 0x17, ssp = 0x11, cycle = 0xc00,
    time = 0xc01, instret = 0xc02, vl = 0xc20, vtype = 0xc21, vlenb = 0xc22, cycleh = 0xc80, timeh = 0xc81, instreth = 0xc82, sstatus
    = 0x100, sedeleg = 0x102, sideleg = 0x103, sie = 0x104, stvec = 0x105, scounteren = 0x106, senvcfg = 0x10a, scountinhibit = 0x120,
    sscratch = 0x140, sepc = 0x141, scause = 0x142, stval = 0x143, sip = 0x144, stimecmp = 0x14d, stimecmph = 0x15d, siselect = 0x150,
    sireg = 0x151, stopei = 0x15c, stopi = 0xdb0, sieh = 0x114, siph = 0x154, satp = 0x180, scontext = 0x5a8, scountovf = 0xda0,
    sctrctl = 0x14e, sctrstatus = 0x14f, sctrdepth = 0x15f, vsstatus = 0x200, vsie = 0x204, vstvec = 0x205, vsscratch = 0x240, vsepc =
    0x241, vscause = 0x242, vstval = 0x243, vsip = 0x244, vstimecmp = 0x24d, vstimecmph = 0x25d, vsatp = 0x280, vsiselect = 0x250,
    vsireg = 0x251, vstopei = 0x25c, vstopi = 0xeb0, vsieh = 0x214, vsiph = 0x254, hstatus = 0x600, hedeleg = 0x602, hideleg = 0x603,
    hie = 0x604, hcounteren = 0x606, hgeie = 0x607, htval = 0x643, hip = 0x644, hvip = 0x645, htinst = 0x64a, hgeip = 0xe12, henvcfg =
    0x60a, henvcfgh = 0x61a, hgatp = 0x680, hcontext = 0x6a8, htimedelta = 0x605, htimedeltah = 0x615, hedelegh = 0x612, hvien =
    0x608, hvictl = 0x609, hviprio1 = 0x646, hviprio2 = 0x647, mvendorid = 0xf11, marchid = 0xf12, mimpid = 0xf13, mhartid = 0xf14,
    mconfigptr = 0xf15, mstatus = 0x300, misa = 0x301, medeleg = 0x302, mideleg = 0x303, mie = 0x304, mtvec = 0x305, mcounteren =
    0x306, mvien = 0x308, mvip = 0x309, mstatush = 0x310, medelegh = 0x312, mcountinhibit = 0x320, mscratch = 0x340, mepc = 0x341,
    mcause = 0x342, mtval = 0x343, mip = 0x344, mtinst = 0x34a, mtval2 = 0x34b, miselect = 0x350, mireg = 0x351, mtopei = 0x35c, mtopi
    = 0xfb0, mieh = 0x314, miph = 0x354, menvcfg = 0x30a, menvcfgh = 0x31a, mseccfg = 0x747, mseccfgh = 0x757, mcycle = 0xb00,
    minstret = 0xb02, mcycleh = 0xb80, minstreth = 0xb82, tselect = 0x7a0, tdata1 = 0x7a1, tdata2 = 0x7a2, tdata3 = 0x7a3, tinfo =
    0x7a4, tcontrol = 0x7a5, mcontext = 0x7a8, mscontext = 0x7aa, dcsr = 0x7b0, dpc = 0x7b1, dscratch0 = 0x7b2, dscratch1 = 0x7b3,
    mnscratch = 0x740, mnepc = 0x741, mncause = 0x742, mnstatus = 0x744, mctrctl = 0x34e, vsctrctl = 0x24e
)
# with a number in the name: name, first address, from, to, what follows
CSRS = [
    ('hpmcounter', 0xc00, 3, 31, ''),
    ('hpmcounter', 0xc80, 3, 31, 'h'),
    ('mhpmcounter', 0xb00, 3, 31, ''),
    ('mhpmcounter', 0xb80, 3, 31, 'h'),
    ('mhpmevent', 0x320, 3, 31, ''),
    ('mhpmevent', 0x720, 3, 31, 'h'),
    ('pmpcfg', 0x3a0, 0, 15, ''),
    ('pmpaddr', 0x3b0, 0, 63, ''),
    ('sstateen', 0x10c, 0, 3, ''),
    ('mstateen', 0x30c, 0, 3, ''),
    ('mstateen', 0x31c, 0, 3, 'h'),
    ('hstateen', 0x60c, 0, 3, ''),
    ('hstateen', 0x61c, 0, 3, 'h'),
]

if __name__ == '__main__':
    T = [t for _, t in sorted(enumerate(T), key=lambda x: (x[1][0], x[0]))]
    out = '''//! Instructions of RISC-V beyond the base: Zba, Zbb, Zbc, Zbs, Zk*, Zicond, Zfh, Zfa, Q, the hypervisor,
//! vectors (V 1.0, Zvfh, Zvfbf*) and the vector codes (Zvb*, Zvk*).
//!
//! Made by tools/gen_riscv_table.py, which holds them as the manual writes them. Change the script, not
//! this file.

/// `form`: one letter for each operand, see riscv_more.sig. `only`: 32 or 64 when one of them lacks it.
pub const Row = struct { name: []const u8, form: []const u8, word: u32, only: u8 = 0 };

/// Sorted by name.
pub const rows = [_]Row{
'''
    for n, f, w, o in T:
        out += f'    .{{ .name = "{n}", .form = "{f}", .word = 0x{w:08x}' + (', .only = 64' if o == '6' else ', .only = 32' if o == '3' else '') + ' },\n'
    c = dict(CSR)
    for n, b, lo, hi, s in CSRS:
        for k in range(lo, hi + 1): c[f'{n}{k}{s}'] = b + k
    out += '''};

/// Control and status registers. `only32`: the upper half of one that RV64 has as a whole.
pub const Csr = struct { name: []const u8, number: u32, only32: bool = false };
pub const csrs = [_]Csr{
'''
    for n, a in c.items():
        half = n[-1] == 'h' and 'scratch' not in n or n[:6] == 'pmpcfg' and int(n[6:]) & 1
        out += f'    .{{ .name = "{n}", .number = 0x{a:03x}' + (', .only32 = true' if half else '') + ' },\n'
    open(sys.argv[1], 'w', newline='\n').write(out + '};\n')
    print(len(T), 'rows')
