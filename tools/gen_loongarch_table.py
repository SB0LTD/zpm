#!/usr/bin/env python3
"""Writes src/assembler/loongarch_table.sig: the vectors of LoongArch (LSX with 128 bits, LASX with 256)
and what the table in loongarch.sig lacks, as the manual has them.

    python tools/gen_loongarch_table.py src/assembler/loongarch_table.sig

An operand is one letter, some with a number, in the order of the assembly:
    d j k a   vector registers at 0, 5, 10, 15: $vr, or $xr where the name begins with xv or is vext2xv
    D J K     general registers at 0, 5, 10      p q r  registers of floating point there     c  a flag at 0
    uN sN     N bits at 10 without and with a sign       eN  N bits at 0 without
    oN        a distance of N bits at 10, in units that make it 12 bits      l  12 bits at 10, or a relocation
    tN        a distance of 8 bits at 10 in units of 1 << N      iN  the number of an element, N bits at 18
    w         13 bits at 5 with a sign           y  10 bits at 5 with a sign
"""
import sys

T = []


def E(n, form, w): T.append((n, form, w))


def both(n, form, w, wide=0x04000000):
    """An instruction of LSX and its twin of LASX."""
    E(n, form, w); E('x' + n, form, w + wide)


STEP = 0x8000
BHWD = ('b', 'h', 'w', 'd')
U = lambda s: s + 'u'

# Three registers, all sizes.
for n, w, un in (('vseq', 0x7000, 0), ('vsle', 0x7002, 0), ('vsle', 0x7004, 1), ('vslt', 0x7006, 0), ('vslt', 0x7008, 1), ('vadd', 0x700a, 0), ('vsub', 0x700c, 0), ('vsadd', 0x7046, 0), ('vssub', 0x7048, 0),
                 ('vsadd', 0x704a, 1), ('vssub', 0x704c, 1), ('vadda', 0x705c, 0), ('vabsd', 0x7060, 0), ('vabsd', 0x7062, 1), ('vavg', 0x7064, 0), ('vavg', 0x7066, 1), ('vavgr', 0x7068, 0), ('vavgr', 0x706a, 1),
                 ('vmax', 0x7070, 0), ('vmin', 0x7072, 0), ('vmax', 0x7074, 1), ('vmin', 0x7076, 1), ('vmul', 0x7084, 0), ('vmuh', 0x7086, 0), ('vmuh', 0x7088, 1), ('vmadd', 0x70a8, 0), ('vmsub', 0x70aa, 0),
                 ('vdiv', 0x70e0, 0), ('vmod', 0x70e2, 0), ('vdiv', 0x70e4, 1), ('vmod', 0x70e6, 1), ('vsll', 0x70e8, 0), ('vsrl', 0x70ea, 0), ('vsra', 0x70ec, 0), ('vrotr', 0x70ee, 0), ('vsrlr', 0x70f0, 0), ('vsrar', 0x70f2, 0),
                 ('vbitclr', 0x710c, 0), ('vbitset', 0x710e, 0), ('vbitrev', 0x7110, 0), ('vpackev', 0x7116, 0), ('vpackod', 0x7118, 0), ('vilvl', 0x711a, 0), ('vilvh', 0x711c, 0), ('vpickev', 0x711e, 0), ('vpickod', 0x7120, 0), ('vsigncov', 0x712e, 0)):
    for k, s in enumerate(BHWD): both(f'{n}.{s}' + 'u' * un, 'djk', (w << 16) + k * STEP)
for k, s in enumerate(BHWD): both(f'vreplve.{s}', 'djK', 0x71220000 + k * STEP)
# To twice the size: the even elements, the odd ones, neighbours.
TWICE = (('b', 'h'), ('h', 'w'), ('w', 'd'), ('d', 'q'))
for n, w, kind in (('vaddwev', 0x701e, 0), ('vsubwev', 0x7020, 0), ('vaddwod', 0x7022, 0), ('vsubwod', 0x7024, 0), ('vaddwev', 0x702e, 1), ('vsubwev', 0x7030, 1), ('vaddwod', 0x7032, 1), ('vsubwod', 0x7034, 1), ('vaddwev', 0x703e, 2), ('vaddwod', 0x7040, 2),
                   ('vmulwev', 0x7090, 0), ('vmulwod', 0x7092, 0), ('vmulwev', 0x7098, 1), ('vmulwod', 0x709a, 1), ('vmulwev', 0x70a0, 2), ('vmulwod', 0x70a2, 2),
                   ('vmaddwev', 0x70ac, 0), ('vmaddwod', 0x70ae, 0), ('vmaddwev', 0x70b4, 1), ('vmaddwod', 0x70b6, 1), ('vmaddwev', 0x70bc, 2), ('vmaddwod', 0x70be, 2),
                   ('vhaddw', 0x7054, 3), ('vhsubw', 0x7056, 3), ('vhaddw', 0x7058, 4), ('vhsubw', 0x705a, 4)):
    for k, (s, l) in enumerate(TWICE):
        both(n + (f'.{l}.{s}', f'.{l}.{s}u', f'.{l}.{s}u.{s}', f'.{l}.{s}', f'.{l}u.{s}u')[kind], 'djk', (w << 16) + k * STEP)
# To half the size.
HALF = (('h', 'b'), ('w', 'h'), ('d', 'w'), ('q', 'd'))
for n, w, un in (('vsrln', 0x70f4, 0), ('vsran', 0x70f6, 0), ('vsrlrn', 0x70f8, 0), ('vsrarn', 0x70fa, 0), ('vssrln', 0x70fc, 0), ('vssran', 0x70fe, 0), ('vssrlrn', 0x7100, 0), ('vssrarn', 0x7102, 0),
                 ('vssrln', 0x7104, 1), ('vssran', 0x7106, 1), ('vssrlrn', 0x7108, 1), ('vssrarn', 0x710a, 1)):
    for k, (l, s) in enumerate(HALF[:3], 1): both(f'{n}.{s}{"u" * un}.{l}', 'djk', (w << 16) + k * STEP)
for n, w, un in (('vsrlni', 0x7340, 0), ('vsrlrni', 0x7344, 0), ('vssrlni', 0x7348, 0), ('vssrlni', 0x734c, 1), ('vssrlrni', 0x7350, 0), ('vssrlrni', 0x7354, 1),
                 ('vsrani', 0x7358, 0), ('vsrarni', 0x735c, 0), ('vssrani', 0x7360, 0), ('vssrani', 0x7364, 1), ('vssrarni', 0x7368, 0), ('vssrarni', 0x736c, 1)):
    for k, (l, s) in enumerate(HALF): both(f'{n}.{s}{"u" * un}.{l}', f'dju{k + 4}', (w << 16) + (0x4000 << k))
for k, n in enumerate(('vand.v', 'vor.v', 'vxor.v', 'vnor.v', 'vandn.v', 'vorn.v')): both(n, 'djk', 0x71260000 + k * STEP)
both('vfrstp.b', 'djk', 0x712b0000); both('vfrstp.h', 'djk', 0x712b8000); both('vadd.q', 'djk', 0x712d0000); both('vsub.q', 'djk', 0x712d8000)

# Floating point.
for n, w in (('vfadd', 0x7130), ('vfsub', 0x7132), ('vfmul', 0x7138), ('vfdiv', 0x713a), ('vfmax', 0x713c), ('vfmin', 0x713e), ('vfmaxa', 0x7140), ('vfmina', 0x7142)):
    both(n + '.s', 'djk', (w << 16) + STEP); both(n + '.d', 'djk', (w << 16) + 2 * STEP)
for k, n in enumerate(('vfcvt.h.s', 'vfcvt.s.d')): both(n, 'djk', 0x71460000 + k * STEP)
both('vffint.s.l', 'djk', 0x71480000)
for k, n in enumerate(('vftint', 'vftintrm', 'vftintrp', 'vftintrz', 'vftintrne')): both(n + '.w.d', 'djk', 0x71498000 + k * STEP)
for k, s in enumerate('hwd'): both('vshuf.' + s, 'djk', 0x717a8000 + k * STEP)
for n, w in (('vfmadd', 0x0910), ('vfmsub', 0x0950), ('vfnmadd', 0x0990), ('vfnmsub', 0x09d0)):
    both(n + '.s', 'djka', w << 16, 0x01000000); both(n + '.d', 'djka', w + 0x10 << 16, 0x01000000)
for n, k in dict(caf=0, saf=1, clt=2, slt=3, ceq=4, seq=5, cle=6, sle=7, cun=8, sun=9, cult=10, sult=11, cueq=12, sueq=13, cule=14, sule=15, cne=16, sne=17, cor=20, sor=21, cune=24, sune=25).items():
    both(f'vfcmp.{n}.s', 'djk', 0x0c500000 + k * STEP, 0x00400000); both(f'vfcmp.{n}.d', 'djk', 0x0c600000 + k * STEP, 0x00400000)
both('vbitsel.v', 'djka', 0x0d100000, 0x00100000); both('vshuf.b', 'djka', 0x0d500000, 0x00100000)

# A small number.
for n, w, un in (('vseqi', 0x7280, 0), ('vslei', 0x7282, 0), ('vslei', 0x7284, 1), ('vslti', 0x7286, 0), ('vslti', 0x7288, 1), ('vaddi', 0x728a, 1), ('vsubi', 0x728c, 1), ('vmaxi', 0x7290, 0), ('vmini', 0x7292, 0), ('vmaxi', 0x7294, 1), ('vmini', 0x7296, 1)):
    for k, s in enumerate(BHWD): both(f'{n}.{s}' + 'u' * un, 'dju5' if un else 'djs5', (w << 16) + k * STEP)
both('vbsll.v', 'dju5', 0x728e0000); both('vbsrl.v', 'dju5', 0x728e8000); both('vfrstpi.b', 'dju5', 0x729a0000); both('vfrstpi.h', 'dju5', 0x729a8000)
for n, w, un in (('vrotri', 0x72a0, 0), ('vsrlri', 0x72a4, 0), ('vsrari', 0x72a8, 0), ('vbitclri', 0x7310, 0), ('vbitseti', 0x7314, 0), ('vbitrevi', 0x7318, 0), ('vsat', 0x7324, 0), ('vsat', 0x7328, 1), ('vslli', 0x732c, 0), ('vsrli', 0x7330, 0), ('vsrai', 0x7334, 0)):
    for k, s in enumerate(BHWD): both(f'{n}.{s}' + 'u' * un, f'dju{k + 3}', (w << 16) + (0x2000 << k))
for k, (s, l) in enumerate(TWICE[:3]): both(f'vsllwil.{l}.{s}', f'dju{k + 3}', 0x73080000 + (0x2000 << k)); both(f'vsllwil.{l}u.{s}u', f'dju{k + 3}', 0x730c0000 + (0x2000 << k))
both('vextl.q.d', 'dj', 0x73090000); both('vextl.qu.du', 'dj', 0x730d0000)
for k, s in enumerate('dwhb'): both('vextrins.' + s, 'dju8', 0x73800000 + (k << 18))
for k, s in enumerate(BHWD): both('vshuf4i.' + s, 'dju8', 0x73900000 + (k << 18))
for n, w in (('vbitseli', 0x73c4), ('vandi', 0x73d0), ('vori', 0x73d4), ('vxori', 0x73d8), ('vnori', 0x73dc)): both(n + '.b', 'dju8', w << 16)
both('vldi', 'dw', 0x73e00000); both('vpermi.w', 'dju8', 0x73e40000)
for k, s in enumerate(BHWD): both('vrepli.' + s, 'dy', 0x73e00000 + k * STEP)

# Two registers.
def pairs(w, names):
    for k, n in enumerate(names.split()):
        if n != '-': both(n, 'dj', w + k * 0x400)
def four(n): return ' '.join(f'{n}.{s}' for s in BHWD) + ' '
def two(n): return f'- {n}.s {n}.d - '
pairs(0x729c0000, four('vclo') + four('vclz') + four('vpcnt') + four('vneg') + four('vmskltz') + 'vmskgez.b - - - vmsknz.b')
both('vseteqz.v', 'cj', 0x729c9800); both('vsetnez.v', 'cj', 0x729c9c00)
for k, s in enumerate(BHWD): both('vsetanyeqz.' + s, 'cj', 0x729ca000 + k * 0x400); both('vsetallnez.' + s, 'cj', 0x729cb000 + k * 0x400)
pairs(0x729cc000, ''.join(two(n) for n in 'vflogb vfclass vfsqrt vfrecip vfrsqrt vfrecipe vfrsqrte vfrint vfrintrm vfrintrp vfrintrz vfrintrne'.split()))
pairs(0x729de800, 'vfcvtl.s.h vfcvth.s.h vfcvtl.d.s vfcvth.d.s - - vffint.s.w vffint.s.wu vffint.d.l vffint.d.lu vffintl.d.w vffinth.d.w')
pairs(0x729e3000, 'vftint.w.s vftint.l.d vftintrm.w.s vftintrm.l.d vftintrp.w.s vftintrp.l.d vftintrz.w.s vftintrz.l.d vftintrne.w.s vftintrne.l.d vftint.wu.s vftint.lu.d - - - - vftintrz.wu.s vftintrz.lu.d - - '
      'vftintl.l.s vftinth.l.s vftintrml.l.s vftintrmh.l.s vftintrpl.l.s vftintrph.l.s vftintrzl.l.s vftintrzh.l.s vftintrnel.l.s vftintrneh.l.s')
pairs(0x729ee000, 'vexth.h.b vexth.w.h vexth.d.w vexth.q.d vexth.hu.bu vexth.wu.hu vexth.du.wu vexth.qu.du')
for k, s in enumerate(BHWD): both('vreplgr2vr.' + s, 'dJ', 0x729f0000 + k * 0x400)

# One element.
for k, s in enumerate(BHWD):
    at = (0x8000, 0xc000, 0xe000, 0xf000)[k]
    E('vinsgr2vr.' + s, f'dJu{4 - k}', 0x72eb0000 + at); E('vpickve2gr.' + s, f'Dju{4 - k}', 0x72ef0000 + at); E('vpickve2gr.' + s + 'u', f'Dju{4 - k}', 0x72f30000 + at)
    E('vreplvei.' + s, f'dju{4 - k}', 0x72f70000 + at); E('xvrepl128vei.' + s, f'dju{4 - k}', 0x76f70000 + at)
for k, s in enumerate('wd'):
    at = (0xc000, 0xe000)[k]
    for n, f, w in (('xvinsgr2vr', 'dJ', 0x76eb), ('xvpickve2gr', 'Dj', 0x76ef), ('xvinsve0', 'dj', 0x76ff), ('xvpickve', 'dj', 0x7703)): E(f'{n}.{s}', f'{f}u{3 - k}', (w << 16) + at)
    E(f'xvpickve2gr.{s}u', f'Dju{3 - k}', 0x76f30000 + at)
for s, at in zip('bhwdq', (0, 0x8000, 0xc000, 0xe000, 0xf000)): E('xvreplve0.' + s, 'dj', 0x77070000 + at)
for k, n in enumerate('h.b w.b d.b w.h d.h d.w hu.bu wu.bu du.bu wu.hu du.hu du.wu'.split()): E('vext2xv.' + n, 'dj', 0x769f1000 + k * 0x400)
E('xvhseli.d', 'dju5', 0x769f8000); E('xvperm.w', 'djk', 0x757d0000); E('xvpermi.d', 'dju8', 0x77e80000); E('xvpermi.q', 'dju8', 0x77ec0000)

# Memory.
E('vld', 'dJl', 0x2c000000); E('vst', 'dJl', 0x2c400000); E('xvld', 'dJl', 0x2c800000); E('xvst', 'dJl', 0x2cc00000)
for n, w in (('vldx', 0x3840), ('vstx', 0x3844), ('xvldx', 0x3848), ('xvstx', 0x384c)): E(n, 'dJK', w << 16)
for k, s in enumerate('dwhb'):
    both('vldrepl.' + s, f'dJo{9 + k}', 0x30000000 + (0x100000 << k), 0x02000000)
    E('vstelm.' + s, f'dJt{3 - k}i{1 + k}', 0x31000000 + (0x100000 << k)); E('xvstelm.' + s, f'dJt{3 - k}i{2 + k}', 0x33000000 + (0x100000 << k))

# General registers and floating point.
for k, s in enumerate('bh'):
    for n, w in (('amcas', 0x3858), ('amcas_db', 0x385a), ('amswap', 0x385c), ('amadd', 0x385d), ('amswap_db', 0x385e), ('amadd_db', 0x385f)): E(f'{n}.{s}', 'DKJ', (w << 16) + k * STEP)
E('sc.q', 'DKJ', 0x38570000)
for k, n in enumerate(('llacq.w', 'screl.w', 'llacq.d', 'screl.d')): E(n, 'DJ', 0x38578000 + k * 0x400)
for k, s in enumerate(BHWD):
    E(f'crc.w.{s}.w', 'DJK', 0x00240000 + k * STEP); E(f'crcc.w.{s}.w', 'DJK', 0x00260000 + k * STEP)
    for n, w in (('ldgt', 0x3878), ('ldle', 0x387a), ('stgt', 0x387c), ('stle', 0x387e)): E(f'{n}.{s}', 'DJK', (w << 16) + k * STEP)
    E('iocsrrd.' + s, 'DJ', 0x06480000 + k * 0x400); E('iocsrwr.' + s, 'DJ', 0x06481000 + k * 0x400)
for k, s in enumerate('sd'):
    for n, w in (('fldgt', 0x3874), ('fldle', 0x3875), ('fstgt', 0x3876), ('fstle', 0x3877)): E(f'{n}.{s}', 'pJK', (w << 16) + k * STEP)
    E('fmaxa.' + s, 'pqr', 0x010c8000 + k * STEP); E('fmina.' + s, 'pqr', 0x010e8000 + k * STEP); E('frecipe.' + s, 'pq', 0x01147400 + k * 0x400); E('frsqrte.' + s, 'pq', 0x01148400 + k * 0x400)
E('asrtle.d', 'JK', 0x00010000); E('asrtgt.d', 'JK', 0x00018000); E('preldx', 'e5JK', 0x382c0000); E('cacop', 'e5Js12', 0x06000000); E('invtlb', 'e5JK', 0x06498000)
E('lddir', 'DJu8', 0x06400000); E('ldpte', 'Ju8', 0x06440000); E('rdcntvl.w', 'D', 0x00006000); E('rdcntvh.w', 'D', 0x00006400); E('rdcntid.w', 'J', 0x00006000)
for k, n in enumerate(('tlbclr', 'tlbflush', 'tlbsrch', 'tlbrd', 'tlbwr', 'tlbfill')): E(n, '', 0x06482000 + k * 0x400)
E('gtlbflush', '', 0x06482401); E('dbcl', 'e15', 0x002a8000); E('hvcl', 'e15', 0x002b8000); E('gcsrrd', 'Du14', 0x05000000); E('gcsrwr', 'Du14', 0x05000020); E('gcsrxchg', 'DJu14', 0x05000000)

# For the translation of other processors' programs, without those that are only for x86 and ARM.
for k, s in enumerate(BHWD):
    for n, w in (('adc', 0x0030), ('sbc', 0x0032), ('rcr', 0x0034)): E(f'{n}.{s}', 'DJK', (w << 16) + k * STEP)
    E('rcri.' + s, f'DJu{k + 3}', 0x00500000 + (0x2000 << k))
for k, s in enumerate('bh'): E('rotr.' + s, 'DJK', 0x001a0000 + k * STEP); E('rotri.' + s, f'DJu{k + 3}', 0x004c0000 + (0x2000 << k))
for k, s in enumerate('wd'):
    E('addu12i.' + s, 'DJs5', 0x00290000 + k * STEP)
    for n, w in (('ldl', 0x2e00), ('ldr', 0x2e40), ('stl', 0x2f00), ('str', 0x2f40)): E(f'{n}.{s}', 'DJs12', (w << 16) + k * 0x800000)
E('fcvt.ld.d', 'pq', 0x0114e000); E('fcvt.ud.d', 'pq', 0x0114e400); E('fcvt.d.ld', 'pqr', 0x01150000)

if __name__ == '__main__':
    T.sort()
    out = '''//! The vectors of LoongArch, LSX and LASX, and what the table in loongarch.sig lacks.
//!
//! Made by tools/gen_loongarch_table.py, which holds them as the manual writes them. Change the script,
//! not this file.

/// `form`: the operands, see loongarch_more.sig.
pub const Row = struct { name: []const u8, form: []const u8, word: u32 };

/// Sorted by name; each has one form.
pub const rows = [_]Row{
'''
    for n, f, w in T: out += f'    .{{ .name = "{n}", .form = "{f}", .word = 0x{w:08x} }},\n'
    open(sys.argv[1], 'w', newline='\n').write(out + '};\n')
    print(len(T), 'rows')
