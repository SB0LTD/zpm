#!/usr/bin/env python3
"""Writes src/assembler/mips_table.sig: MSA, DSP and what else the table in mips.sig lacks, as the manuals
have them.

    python tools/gen_mips_table.py src/assembler/mips_table.sig

An operand is one letter, some with numbers, in the order of the assembly:
    W X Y        vector registers at 6, 11, 16
    S T D G      general registers at 21, 16, 11, 6;  Q  one at 21 and at 16;  R  one at 21 that may stand twice
    d s t        registers of floating point at 6, 11, 16
    a A          an accumulator, $ac0 to $ac3, at 11, at 21
    K k          a control register of MSA at 6, at 11
    eN           [n], N bits at 16, no comma in front;   r  [register] at 16, likewise
    uA.N sA.N    N bits at A without and with a sign
    vN           a number of N bits at 16, with a sign, for two units
    I            index(base): 16 and 21;  P  (base) at 21
    oN           an address of MSA: 10 bits at 16 in units of 2^N, base at 11
    E O          an address: 9 bits at 7, 16 bits; base at 21
    x y          lsb, size of a field of 64 bits
    B            the target of a branch with an instruction behind it;  b  without;  c  21 bits, without
    lN           an address relative to the instruction: 19 bits of words, 18 of doublewords
    ?            this operand and the rest may be missing, and are 0
Groups: six, old: only release 6, only those before it; big: only 64 bits; the others are for the check.
"""
import sys

T = []


def E(n, form, w, *g): T.append((n, form, w, g))
def names(text): return enumerate(text.split())
DF = 'bhwd'
B0 = 0x78000000
# ---------------------------------------------------------------- MSA
for minor, text in ((0x0d, 'sll sra srl bclr bset bneg binsl binsr'), (0x0e, 'addv subv max_s max_u min_s min_u max_a min_a'), (0x0f, 'ceq - clt_s clt_u cle_s cle_u'), (0x10, 'add_a adds_a adds_s adds_u ave_s ave_u aver_s aver_u'), (0x11, 'subs_s subs_u subsus_u subsuu_s asub_s asub_u'),
                    (0x12, 'mulv maddv msubv - div_s div_u mod_s mod_u'), (0x13, 'dotp_s dotp_u dpadd_s dpadd_u dpsub_s dpsub_u'), (0x14, 'sld splat pckev pckod ilvl ilvr ilvev ilvod'), (0x15, 'vshf srar srlr - hadd_s hadd_u hsub_s hsub_u')):
    for k, n in names(text):
        for f, s in enumerate(DF):
            if n != '-' and not (f == 0 and (minor == 0x13 or n[0] == 'h')): E(f'{n}.{s}', 'WXr' if n in ('sld', 'splat') else 'WXY', B0 | k << 23 | f << 21 | minor, 'msa')
for minor, text in ((0x1a, 'fcaf fcun fceq fcueq fclt fcult fcle fcule fsaf fsun fseq fsueq fslt fsult fsle fsule'), (0x1b, 'fadd fsub fmul fdiv fmadd fmsub - fexp2 fexdo - ftq - fmin fmin_a fmax fmax_a'), (0x1c, '- fcor fcune fcne mul_q madd_q msub_q - - fsor fsune fsne mulr_q maddr_q msubr_q')):
    for k, n in names(text):
        for f, s in enumerate('hw' if n[-2:] == '_q' or n in ('fexdo', 'ftq') else 'wd'):
            if n != '-': E(f'{n}.{s}', 'WXY', B0 | k << 22 | f << 21 | minor, 'msa')
for minor, text in ((6, 'addvi subvi maxi_s maxi_u mini_s mini_u'), (7, 'ceqi - clti_s clti_u clei_s clei_u')):
    for k, n in names(text):
        for f, s in enumerate(DF):
            if n != '-': E(f'{n}.{s}', 'WXs16.5' if n[-2:] == '_s' or n == 'ceqi' else 'WXu16.5', B0 | k << 23 | f << 21 | minor, 'msa')
for f, s in enumerate(DF):
    E(f'ldi.{s}', 'Ws11.10', B0 | 6 << 23 | f << 21 | 7, 'msa'); E(f'ld.{s}', f'Wo{f}', B0 | 0x20 | f, 'msa'); E(f'st.{s}', f'Wo{f}', B0 | 0x24 | f, 'msa')
    E(f'bz.{s}', 'YB', 0x47000000 | f << 21, 'msa'); E(f'bnz.{s}', 'YB', 0x47800000 | f << 21, 'msa')
    bit = (0x70, 0x60, 0x40, 0)[f]
    for minor, text in ((9, 'slli srai srli bclri bseti bnegi binsli binsri'), (10, 'sat_s sat_u srari srlri')):
        for k, n in names(text): E(f'{n}.{s}', f'WXu16.{3 + f}', B0 | k << 23 | bit << 16 | minor, 'msa')
    el = (0, 0x20, 0x30, 0x38)[f] << 16 | 0x19; big = ('big',) if f == 3 else ()
    E(f'sldi.{s}', f'WXe{4 - f}', B0 | el, 'msa'); E(f'splati.{s}', f'WXe{4 - f}', B0 | 1 << 22 | el, 'msa'); E(f'copy_s.{s}', f'GXe{4 - f}', B0 | 2 << 22 | el, 'msa', *big)
    if f < 3: E(f'copy_u.{s}', f'GXe{4 - f}', B0 | 3 << 22 | el, 'msa', *(('big',) if f == 2 else ()))
    E(f'insert.{s}', f'We{4 - f}D', B0 | 4 << 22 | el, 'msa', *big); E(f'insve.{s}', f'We{4 - f}Xz', B0 | 5 << 22 | el, 'msa')
    E(f'fill.{s}', 'WD', 0x7b00001e | f << 16, 'msa', *big)
    for k, n in names('- pcnt nloc nlzc'):
        if k: E(f'{n}.{s}', 'WX', 0x7b00001e | k << 18 | f << 16, 'msa')
for k, n in names('andi.b ori.b nori.b xori.b'): E(n, 'WXu16.8', B0 | k << 24, 'msa')
for k, n in names('bmnzi.b bmzi.b bseli.b'): E(n, 'WXu16.8', B0 | k << 24 | 1, 'msa')
for k, n in names('shf.b shf.h shf.w'): E(n, 'WXu16.8', B0 | k << 24 | 2, 'msa')
for k, n in names('and.v or.v nor.v xor.v bmnz.v bmz.v bsel.v'): E(n, 'WXY', B0 | k << 21 | 0x1e, 'msa')
for k, n in names('fclass ftrunc_s ftrunc_u fsqrt frsqrt frcp frint flog2 fexupl fexupr ffql ffqr ftint_s ftint_u ffint_s ffint_u'):
    for f, s in enumerate('wd'): E(f'{n}.{s}', 'WX', 0x7b20001e | k << 17 | f << 16, 'msa')
E('move.v', 'WX', 0x78be0019, 'msa'); E('ctcmsa', 'KD', 0x783e0019, 'msa'); E('cfcmsa', 'Gk', 0x787e0019, 'msa'); E('bz.v', 'YB', 0x45600000, 'msa'); E('bnz.v', 'YB', 0x45e00000, 'msa')

# ---------------------------------------------------------------- DSP
def dsp(minor, form, text):
    t = text.split()
    for n, k in zip(t[::2], t[1::2]): E(n, form, 0x7c000000 | int(k) << 6 | minor, 'dsp')
dsp(0x10, 'DST', 'addu.qb 0 subu.qb 1 addu_s.qb 4 subu_s.qb 5 muleu_s.ph.qbl 6 muleu_s.ph.qbr 7 addu.ph 8 subu.ph 9 addq.ph 10 subq.ph 11 addu_s.ph 12 subu_s.ph 13 addq_s.ph 14 subq_s.ph 15 addsc 16 addwc 17 modsub 18 addq_s.w 22 subq_s.w 23 muleq_s.w.phl 28 muleq_s.w.phr 29 mulq_s.ph 30 mulq_rs.ph 31'); dsp(0x10, 'DS', 'raddu.w.qb 20')
dsp(0x11, 'ST', 'cmpu.eq.qb 0 cmpu.lt.qb 1 cmpu.le.qb 2 cmp.eq.ph 8 cmp.lt.ph 9 cmp.le.ph 10'); dsp(0x11, 'TSu11.5', 'precr_sra.ph.w 30 precr_sra_r.ph.w 31')
dsp(0x11, 'DST', 'pick.qb 3 cmpgu.eq.qb 4 cmpgu.lt.qb 5 cmpgu.le.qb 6 pick.ph 11 precrq.qb.ph 12 precr.qb.ph 13 packrl.ph 14 precrqu_s.qb.ph 15 precrq.ph.w 20 precrq_rs.ph.w 21 cmpgdu.eq.qb 24 cmpgdu.lt.qb 25 cmpgdu.le.qb 26')
dsp(0x12, 'DT', 'absq_s.qb 1 replv.qb 3 precequ.ph.qbl 4 precequ.ph.qbr 5 precequ.ph.qbla 6 precequ.ph.qbra 7 absq_s.ph 9 replv.ph 11 preceq.w.phl 12 preceq.w.phr 13 absq_s.w 17 bitrev 27 preceu.ph.qbl 28 preceu.ph.qbr 29 preceu.ph.qbla 30 preceu.ph.qbra 31'); dsp(0x12, 'Du16.8', 'repl.qb 2'); dsp(0x12, 'Ds16.10', 'repl.ph 10')
dsp(0x13, 'DTu21.3', 'shll.qb 0 shrl.qb 1 shra.qb 4 shra_r.qb 5'); dsp(0x13, 'DTu21.4', 'shll.ph 8 shra.ph 9 shll_s.ph 12 shra_r.ph 13 shrl.ph 25'); dsp(0x13, 'DTu21.5', 'shll_s.w 20 shra_r.w 21')
dsp(0x13, 'DTS', 'shllv.qb 2 shrlv.qb 3 shrav.qb 6 shrav_r.qb 7 shllv.ph 10 shrav.ph 11 shllv_s.ph 14 shrav_r.ph 15 shllv_s.w 22 shrav_r.w 23 shrlv.ph 27')
dsp(0x18, 'DST', 'adduh.qb 0 subuh.qb 1 adduh_r.qb 2 subuh_r.qb 3 addqh.ph 8 subqh.ph 9 addqh_r.ph 10 subqh_r.ph 11 mul.ph 12 mul_s.ph 14 addqh.w 16 subqh.w 17 addqh_r.w 18 subqh_r.w 19 mulq_s.w 22 mulq_rs.w 23')
dsp(0x30, 'aST', 'dpa.w.ph 0 dps.w.ph 1 mulsa.w.ph 2 dpau.h.qbl 3 dpaq_s.w.ph 4 dpsq_s.w.ph 5 mulsaq_s.w.ph 6 dpau.h.qbr 7 dpax.w.ph 8 dpsx.w.ph 9 dpsu.h.qbl 11 dpaq_sa.l.w 12 dpsq_sa.l.w 13 dpsu.h.qbr 15 maq_sa.w.phl 16 maq_sa.w.phr 18 maq_s.w.phl 20 maq_s.w.phr 22 dpaqx_s.w.ph 24 dpsqx_s.w.ph 25 dpaqx_sa.w.ph 26 dpsqx_sa.w.ph 27')
dsp(0x38, 'Tau21.5', 'extr.w 0 extp 2 extr_r.w 4 extr_rs.w 6 extpdp 10 extr_s.h 14'); dsp(0x38, 'TaS', 'extrv.w 1 extpv 3 extrv_r.w 5 extrv_rs.w 7 extpdpv 11 extrv_s.h 15'); dsp(0x38, 'as20.6', 'shilo 26'); dsp(0x38, 'aS', 'shilov 27'); dsp(0x38, 'Sa', 'mthlip 31'); dsp(0x38, 'Du16.10', 'rddsp 18'); dsp(0x38, 'Su11.10', 'wrdsp 19')
dsp(0x31, 'TSu11.5', 'append 0 prepend 1'); dsp(0x31, 'TSu11.2', 'balign 16'); dsp(0x0c, 'TS', 'insv 0'); dsp(0x0a, 'DI', 'lwx 0 lhx 4 lbux 6'); E('bposge32', 'B', 0x041c0000, 'dsp')
# With an accumulator named; the plain ones are in mips.sig.
for n, w in (('mult', 0x18), ('multu', 0x19), ('madd', 0x70000000), ('maddu', 0x70000001), ('msub', 0x70000004), ('msubu', 0x70000005)): E(n + ' $ac', 'aST', w, 'dsp')
E('mfhi $ac', 'DA', 0x10, 'dsp'); E('mflo $ac', 'DA', 0x12, 'dsp'); E('mthi $ac', 'Sa', 0x11, 'dsp'); E('mtlo $ac', 'Sa', 0x13, 'dsp')

# ---------------------------------------------------------------- release 6
def six(n, form, w, *g): E(n, form, w, 'six', *g)
for n, k in (('seleqz', 0x14), ('selnez', 0x17), ('mina', 0x1d), ('maxa', 0x1f)): six(n + '.s', 'dst', 0x46000000 | k); six(n + '.d', 'dst', 0x46200000 | k)
six('class.s', 'ds', 0x4600001b); six('class.d', 'ds', 0x4620001b)
six('auipc', 'Ss0.16', 0xec1e0000); six('aluipc', 'Ss0.16', 0xec1f0000)
for n, w in (('addiupc', 0xec000000), ('lapc', 0xec000000), ('lwpc', 0xec080000)): six(n, 'Sl19', w)
six('lwupc', 'Sl19', 0xec100000, 'big'); six('ldpc', 'Sl18', 0xec180000, 'big')
six('align', 'DSTu6.2', 0x7c000220); six('dalign', 'DSTu6.3', 0x7c000224, 'big'); six('daui', 'TSu0.16', 0x74000000, 'big'); six('dahi', 'Ru0.16', 0x04060000, 'big'); six('dati', 'Ru0.16', 0x041e0000, 'big')
for k, s in enumerate('bhwd'):
    g = ('crc', 'big') if k == 3 else ('crc',)
    six('crc32' + s, 'TSz', 0x7c00000f | k << 6, *g); six('crc32c' + s, 'TSz', 0x7c00010f | k << 6, *g)
six('dvp', '?T', 0x41600024); six('evp', '?T', 0x41600004); six('ginvi', 'S', 0x7c00003d, 'ginv'); six('ginvt', 'Su8.2', 0x7c0000bd, 'ginv'); six('sigrie', '?u0.16', 0x04170000)
six('jialc', 'Ts0.16', 0xf8000000); six('jic', 'Ts0.16', 0xd8000000); six('jrc', 'T', 0xd8000000); six('jalrc', 'T', 0xf8000000)
for n, form, w in (('beqzalc', 'Tb', 8), ('bnezalc', 'Tb', 24), ('blezalc', 'Tb', 6), ('bgtzalc', 'Tb', 7), ('bgezalc', 'Qb', 6), ('bltzalc', 'Qb', 7), ('blezc', 'Tb', 22), ('bgezc', 'Qb', 22), ('bgtzc', 'Tb', 23), ('bltzc', 'Qb', 23),
                   ('bgec', 'STb', 22), ('bltc', 'STb', 23), ('bgeuc', 'STb', 6), ('bltuc', 'STb', 7), ('beqc', 'STb', 8), ('bnec', 'STb', 24), ('bovc', 'STb', 8), ('bnvc', 'STb', 24), ('beqzc', 'Sc', 54), ('bnezc', 'Sc', 62)): six(n, form, w << 26)
six('bc2eqz', 'TB', 0x49200000); six('bc2nez', 'TB', 0x49a00000)

# ---------------------------------------------------------------- those before it, and for the system
def old(n, form, w, *g): E(n, form, w, 'old', *g)
for n, w in (('recip', 0x15), ('rsqrt', 0x16)): old(n + '.s', 'ds', 0x46000000 | w); old(n + '.d', 'ds', 0x46200000 | w)
for n, k, f in (('lwxc1', 0, 'dI'), ('ldxc1', 1, 'dI'), ('luxc1', 5, 'dI'), ('swxc1', 8, 'sI'), ('sdxc1', 9, 'sI'), ('suxc1', 13, 'sI'), ('prefx', 15, 'u11.5I')): old(n, f, 0x4c000000 | k)
for n, w in (('add', 0), ('sub', 1), ('mul', 2), ('pll', 0x2c), ('plu', 0x2d), ('pul', 0x2e), ('puu', 0x2f)): old(n + '.ps', 'dst', 0x46c00000 | w, 'fp')
old('addr.ps', 'dst', 0x46c00018, 'mips3d'); old('mulr.ps', 'dst', 0x46c0001a, 'mips3d'); old('cvt.pw.ps', 'ds', 0x46c00024, 'mips3d'); old('cvt.ps.pw', 'ds', 0x46800026, 'mips3d'); old('cvt.ps.s', 'dst', 0x46000026, 'fp'); old('cvt.s.pu', 'ds', 0x46c00020, 'fp'); old('cvt.s.pl', 'ds', 0x46c00028, 'fp')
for n, k in (('bltzl', 2), ('bgezl', 3), ('bltzall', 0x12), ('bgezall', 0x13)): old(n, 'SB', 0x04000000 | k << 16)
old('blezl', 'SB', 0x58000000); old('bgtzl', 'SB', 0x5c000000); E('nal', 'n', 0x04100000)
for n, k in (('tgei', 8), ('tgeiu', 9), ('tlti', 10), ('tltiu', 11), ('teqi', 12), ('tnei', 14)): old(n, 'Ss0.16', 0x04000000 | k << 16)
for n, w in (('lwc2', 0x32), ('ldc2', 0x36), ('swc2', 0x3a), ('sdc2', 0x3e)): old(n, 'TO', w << 26)
for n, w in (('mfc2', 0), ('cfc2', 2), ('mfhc2', 3), ('mtc2', 4), ('ctc2', 6), ('mthc2', 7)): E(n, 'TD' if n in ('cfc2', 'ctc2', 'mfhc2', 'mthc2') else 'TD?u0.3', 0x48000000 | w << 21)
E('dmfc2', 'TD?u0.3', 0x48200000, 'big'); E('dmtc2', 'TD?u0.3', 0x48a00000, 'big'); E('mfhc0', 'TD?u0.3', 0x40400000); E('mthc0', 'TD?u0.3', 0x40c00000)
for n, w, g in (('mfgc0', 0, ()), ('mtgc0', 0x200, ()), ('mfhgc0', 0x400, ()), ('mthgc0', 0x600, ()), ('dmfgc0', 0x100, ('big',)), ('dmtgc0', 0x300, ('big',))): E(n, 'TD?u0.3', 0x40600000 | w, 'virt', *g)
for n, w in (('tlbgr', 9), ('tlbgwi', 10), ('tlbginv', 11), ('tlbginvf', 12), ('tlbgwr', 14), ('tlbgp', 16)): E(n, '', 0x42000000 | w, 'virt')
E('hypcall', '?u11.10', 0x42000028, 'virt'); E('tlbinv', '', 0x42000003, 'eva'); E('tlbinvf', '', 0x42000004, 'eva'); E('eretnc', '', 0x42000058)
for n, k in (('lbe', 0x2c), ('lhe', 0x2d), ('lwe', 0x2f), ('lbue', 0x28), ('lhue', 0x29), ('lle', 0x2e), ('sbe', 0x1c), ('she', 0x1d), ('swe', 0x1f), ('sce', 0x1e)): E(n, 'TE', 0x7c000000 | k, 'eva')
for n, k in (('lwle', 0x19), ('lwre', 0x1a), ('swle', 0x21), ('swre', 0x22)): old(n, 'TE', 0x7c000000 | k, 'eva')
E('cachee', 'u16.5E', 0x7c00001b, 'eva'); E('prefe', 'u16.5E', 0x7c000023, 'eva')
E('dmt', '?T', 0x41600bc1, 'mt'); E('emt', '?T', 0x41600be1, 'mt'); E('dvpe', '?T', 0x41600001, 'mt'); E('evpe', '?T', 0x41600021, 'mt'); E('fork', 'DST', 0x7c000008, 'mt'); E('yield', '%', 0x7c000009, 'mt')
E('rdpgpr', 'DT', 0x41400000); E('wrpgpr', 'DT', 0x41c00000)
for n, k in (('dextm', 1), ('dextu', 2), ('dinsm', 5), ('dinsu', 6)): E(n, 'TSxy', 0x7c000000 | k, 'big')

# ---------------------------------------------------------------- Octeon
def oct(n, form, w): E(n, form, w, 'octeon', 'big', 'old')
def second(form, text):
    t = text.split()
    for n, k in zip(t[::2], t[1::2]): oct(n, form, 0x70000000 | int(k, 16))
second('DST', 'baddu 28 v3mulu 11 vmm0 10 vmulu f'); second('DS', 'pop 2c dpop 2d'); second('TSs6.10', 'seqi 2e snei 2f'); second('TSu6.5u11.5', 'cins 32 cins32 33 exts 3a exts32 3b'); second('S', 'mtm0 8 mtm1 c mtm2 d mtp0 9 mtp1 a mtp2 b'); second('TP', 'saa 18 saad 19')
for n, k in (('bbit0', 0x32), ('bbit032', 0x36), ('bbit1', 0x3a), ('bbit132', 0x3e)): oct(n, 'Su16.5B', k << 26)
for n, w in (('synciobdma', 0x8f), ('syncs', 0x18f), ('syncw', 0x10f), ('syncws', 0x14f)): oct(n, '', w)

if __name__ == '__main__':
    T.sort()
    out = '''//! MSA, DSP, release 6 and what else mips.sig lacks.
//!
//! Made by tools/gen_mips_table.py, which holds them as the manuals write them. Change the script, not
//! this file.

/// `form`: the operands, see mips_more.sig. `only`: 1 release 6, 2 those before it, 4 64 bits.
pub const Row = struct { name: []const u8, form: []const u8, word: u32, only: u8 };

/// Sorted by name; each has one form.
pub const rows = [_]Row{
'''
    for n, f, w, g in T: out += f'    .{{ .name = "{n}", .form = "{f}", .word = 0x{w:08x}, .only = {("six" in g) + 2 * ("old" in g) + 4 * ("big" in g)} }},\n'
    open(sys.argv[1], 'w', newline='\n').write(out + '};\n')
    print(len(T), 'rows')
