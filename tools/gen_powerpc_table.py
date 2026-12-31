#!/usr/bin/env python3
"""Writes src/assembler/powerpc_table.sig: AltiVec, VSX, the matrix unit, decimal numbers and what else
the table in powerpc.sig lacks, as the manual (Power ISA 3.1) has them.

    python tools/gen_powerpc_table.py src/assembler/powerpc_table.sig

An operand is one letter, some with numbers, in the order of the assembly:
    D A B C      general registers at 21, 16, 11, 6      d a b c   registers of floating point there
    E F          an even one with its neighbour of floating point at 21, 16;  H at 11
    v w x y      vector registers at 21, 16, 11, 6       j   one at 16 and at 11
    X Y W Z      registers of VSX at 21, 16, 11, 6 with their highest bits at 0, 2, 1, 3;  V  one as Y and as W
    T            one at 21 with its highest bit at 3 (for memory), t the same at 26 (behind a prefix)
    P Q          a pair of VSX, an even number, at 21 and at 16      G   an accumulator at 23
    R r          a field of conditions at 23, at 18
    uA.N sA.N    N bits at A without and with a sign (gA.N: the negative of one)
    i            32 bits, the upper half in the prefix   o   the bit at 32 + 20 that makes an address relative
    m4 m16 m1    an address: a distance that is a multiple, and a register at 16
    M            an address of 34 bits, and a register at 16;  N  34 bits
    L            the same without a word on how, for pla   S   a register at 21 with its highest bit at 16
    k K          16 bits with a sign and without, in three parts   c   7 bits in three parts   O   a number of 10 bits, its halves turned
    q            a condition at 16      z   6 bits at 11 and 1      h   -512(r) to -8(r)
    I            a 0 or 1 that stands twice
    ?            this operand and the rest may be missing, and are 0
A word of more than 32 bits is a prefix and an instruction.
"""
import sys

T = []


def E(n, form, w): T.append((n, form, w))
def p(first, more): return (first << 26) | (more << 1)
def many(text, form, f):
    """`text` has names, each with its number."""
    t = text.split()
    for n, k in zip(t[::2], t[1::2]): E(n, form, f(int(k)))
VX = lambda k: (4 << 26) | k

# ---------------------------------------------------------------- AltiVec and its successors
many('''vaddcuw 384 vaddfp 10 vaddsbs 768 vaddshs 832 vaddsws 896 vaddubs 512 vadduhs 576 vadduws 640 vadduqm 256 vaddcuq 320 vsubuqm 1280 vsubcuq 1344 vsubcuw 1408 vsubfp 74
vsubsbs 1792 vsubshs 1856 vsubsws 1920 vsububs 1536 vsubuhs 1600 vsubuws 1664 vsumsws 1928 vsum2sws 1672 vsum4sbs 1800 vsum4shs 1608 vsum4ubs 1544
vavgsb 1282 vavgsh 1346 vavgsw 1410 vavgub 1026 vavguh 1090 vavguw 1154 vmaxsb 258 vmaxsh 322 vmaxsw 386 vmaxsd 450 vmaxub 2 vmaxuh 66 vmaxuw 130 vmaxud 194
vminsb 770 vminsh 834 vminsw 898 vminsd 962 vminub 514 vminuh 578 vminuw 642 vminud 706 vmuleub 520 vmuleuh 584 vmuleuw 648 vmuleud 712 vmulesb 776 vmulesh 840 vmulesw 904 vmulesd 968
vmuloub 8 vmulouh 72 vmulouw 136 vmuloud 200 vmulosb 264 vmulosh 328 vmulosw 392 vmulosd 456 vmuluwm 137 vmulld 457 vmulhsw 905 vmulhuw 649 vmulhsd 969 vmulhud 713
vdivsw 395 vdivuw 139 vdivsd 459 vdivud 203 vdivsq 267 vdivuq 11 vdivesw 907 vdiveuw 651 vdivesd 971 vdiveud 715 vdivesq 779 vdiveuq 523 vmodsw 1931 vmoduw 1675 vmodsd 1995 vmodud 1739 vmodsq 1803 vmoduq 1547
vrlb 4 vrlh 68 vrlq 5 vrlqnm 325 vrlqmi 69 vrlwmi 133 vrlwnm 389 vrldmi 197 vrldnm 453 vsl 452 vsr 708 vslo 1036 vsro 1100 vslv 1860 vsrv 1796 vslq 261 vsrq 517 vsraq 773 vsrab 772 vsrah 836 vsrad 964
vmrghb 12 vmrghh 76 vmrglb 268 vmrglh 332 vmrgew 1932 vmrgow 1676 vpkuhum 14 vpkuwum 78 vpkuhus 142 vpkuwus 206 vpkshus 270 vpkswus 334 vpkshss 398 vpkswss 462 vpkpx 782 vpkudum 1102 vpkudus 1230 vpksdus 1358 vpksdss 1486
vmaxfp 1034 vminfp 1098 vbpermq 1356 vbpermd 1484 veqv 1668 vnand 1412 vpmsumb 1032 vpmsumh 1096 vabsdub 1027 vabsduh 1091 vabsduw 1155 vmul10euq 577 vmul10ecuq 65
vcfuged 1357 vpdepd 1485 vpextd 1421 vclzdm 1924 vctzdm 1988''', 'vwx', VX)
for n, k in zip('vcmpequb vcmpequh vcmpequw vcmpequd vcmpgtsb vcmpgtsh vcmpgtsw vcmpgtsd vcmpgtub vcmpgtuh vcmpgtuw vcmpgtud vcmpneb vcmpneh vcmpnew vcmpnezb vcmpnezh vcmpnezw vcmpeqfp vcmpgefp vcmpgtfp vcmpbfp vcmpequq vcmpgtsq vcmpgtuq'.split(),
                (6, 70, 134, 199, 774, 838, 902, 967, 518, 582, 646, 711, 7, 71, 135, 263, 327, 391, 198, 454, 710, 966, 455, 903, 647)): E(n, 'vwx', VX(k)); E(n + '.', 'vwx', VX(k + 1024))
many('vcmpsq 321 vcmpuq 257', 'Rwx', VX)
many('vaddeuqm 60 vaddecuq 61 vsubeuqm 62 vsubecuq 63 vmhaddshs 32 vmhraddshs 33 vmladduhm 34 vmsumudm 35 vmsumubm 36 vmsummbm 37 vmsumuhm 38 vmsumuhs 39 vmsumshm 40 vmsumshs 41 vpermxor 45 vpermr 59 vmsumcud 23', 'vwxy', VX)
many('vmaddfp 46 vnmsubfp 47', 'vwyx', VX); many('maddhd 48 maddhdu 49 maddld 51', 'DABC', VX)
many('vsldbi 22 vsrdbi 534', 'vwxu6.3', VX); E('vspltb', 'vxu16.4', VX(524)); E('vsplth', 'vxu16.3', VX(588)); E('vnot', 'vj', VX(1284))
many('vcfux 778 vcfsx 842 vctuxs 906 vctsxs 970', 'vxu16.5', VX)
many('vupkhsb 526 vupkhsh 590 vupklsb 654 vupklsh 718 vupkhpx 846 vupklpx 974 vupkhsw 1614 vupklsw 1742 vrfin 522 vrfiz 586 vrfip 650 vrfim 714 vrefp 266 vrsqrtefp 330 vexptefp 394 vlogefp 458 vclzb 1794 vclzh 1858 vclzw 1922 vclzd 1986 vpopcntb 1795 vpopcnth 1859 vpopcntw 1923 vpopcntd 1987 vgbbd 1292', 'vx', VX)
def sub(base, form, text):
    t = text.split()
    for n, k in zip(t[::2], t[1::2]): E(n, form, base | int(k) << 16)
sub(VX(1538), 'vx', 'vctzb 28 vctzh 29 vctzw 30 vctzd 31 vnegw 6 vnegd 7 vprtybw 8 vprtybd 9 vprtybq 10 vextsb2w 16 vextsh2w 17 vextsb2d 24 vextsh2d 25 vextsw2d 26 vextsd2q 27'); sub(VX(1538), 'Dx', 'vclzlsbb 0 vctzlsbb 1')
many('vextractub 525 vextractuh 589 vextractuw 653 vextractd 717 vinsertb 781 vinserth 845 vinsertw 909 vinsertd 973', 'vxu16.4', VX); many('vextublx 1549 vextuhlx 1613 vextuwlx 1677 vextubrx 1805 vextuhrx 1869 vextuwrx 1933', 'DAx', VX)
many('vmul10uq 513 vmul10cuq 1', 'vw', VX); many('vshasigmaw 1666 vshasigmad 1730', 'vwu15.1u11.4', VX); many('vclrlb 397 vclrrb 461', 'vwB', VX); E('vgnb', 'Dxu16.3', VX(1228))
for k, n in enumerate(('vstribl', 'vstribr', 'vstrihl', 'vstrihr')): E(n, 'vx', VX(13 | k << 16)); E(n + '.', 'vx', VX(1037 | k << 16))
for k, s in enumerate('bhwdq'):
    E(f'vexpand{s}m', 'vx', VX(1602 | k << 16)); E(f'vextract{s}m', 'Dx', VX(1602 | k + 8 << 16)); E(f'mtvsr{s}m', 'vB', VX(1602 | k + 16 << 16))
    if k < 4: E(f'vcntmb{s}', 'Dxu16.1', VX(1602 | 24 + 2 * k << 16))
many('vextdubvlx 24 vextdubvrx 25 vextduhvlx 26 vextduhvrx 27 vextduwvlx 28 vextduwvrx 29 vextddvlx 30 vextddvrx 31', 'vwxC', VX)
many('vinsblx 527 vinshlx 591 vinswlx 655 vinsdlx 719 vinsbrx 783 vinshrx 847 vinswrx 911 vinsdrx 975', 'vAB', VX); many('vinsbvlx 15 vinshvlx 79 vinswvlx 143 vinsbvrx 271 vinshvrx 335 vinswvrx 399', 'vAx', VX); many('vinsw 207 vinsd 463', 'vBu16.4', VX)
many('bcdadd. 1025 bcdsub. 1089 bcds. 1217 bcdsr. 1473', 'vwxu9.1', VX); many('bcdus. 1153 bcdcpsgn. 833 bcdutrunc. 1345', 'vwx', VX); E('bcdtrunc.', 'vwxu9.1', VX(1281))
sub(VX(1409), 'vxu9.1', 'bcdcfn. 7 bcdcfz. 6 bcdctz. 4 bcdcfsq. 2 bcdsetsgn. 31'); sub(VX(1409), 'vx', 'bcdctn. 5 bcdctsq. 0')
for n, k in (('dst', 342), ('dstt', 342 | 1 << 24), ('dstst', 374), ('dststt', 374 | 1 << 24)): E(n, 'ABu21.2', p(31, k))
E('dss', 'u21.2', p(31, 822)); E('dssall', '', p(31, 822) | 1 << 25)

# ---------------------------------------------------------------- VSX
X3 = lambda k: (60 << 26) | (k << 3)
X2 = lambda k: (60 << 26) | (k << 2)
many('''xsaddsp 0 xsmaddasp 1 xscmpeqdp 3 xssubsp 8 xsmaddmsp 9 xscmpgtdp 11 xsmulsp 16 xsmsubasp 17 xxmrghw 18 xscmpgedp 19 xsdivsp 24 xsmsubmsp 25 xxperm 26 xsadddp 32 xsmaddadp 33 xssubdp 40 xsmaddmdp 41
xsmuldp 48 xsmsubadp 49 xxmrglw 50 xsdivdp 56 xsmsubmdp 57 xxpermr 58 xvaddsp 64 xvmaddasp 65 xvsubsp 72 xvmaddmsp 73 xvmulsp 80 xvmsubasp 81 xvdivsp 88 xvmsubmsp 89 xvadddp 96 xvmaddadp 97 xvsubdp 104 xvmaddmdp 105
xvmuldp 112 xvmsubadp 113 xvdivdp 120 xvmsubmdp 121 xsmaxcdp 128 xsnmaddasp 129 xsmincdp 136 xsnmaddmsp 137 xsmaxjdp 144 xsnmsubasp 145 xsminjdp 152 xsnmsubmsp 153 xsmaxdp 160 xsnmaddadp 161 xsmindp 168 xsnmaddmdp 169 xxlorc 170
xscpsgndp 176 xsnmsubadp 177 xxlnand 178 xsnmsubmdp 185 xxleqv 186 xvmaxsp 192 xvnmaddasp 193 xvminsp 200 xvnmaddmsp 201 xvcpsgnsp 208 xvnmsubasp 209 xvnmsubmsp 217 xvmaxdp 224 xvnmaddadp 225 xvmindp 232 xvnmaddmdp 233
xvcpsgndp 240 xvnmsubadp 241 xvnmsubmdp 249 xviexpsp 216 xviexpdp 248''', 'XYW', X3)
for n, k in (('xvcmpeqsp', 67), ('xvcmpgtsp', 75), ('xvcmpgesp', 83), ('xvcmpeqdp', 99), ('xvcmpgtdp', 107), ('xvcmpgedp', 115)): E(n, 'XYW', X3(k)); E(n + '.', 'XYW', X3(k + 128))
many('xscmpudp 35 xscmpodp 43 xscmpexpdp 59 xstdivdp 61 xvtdivsp 93 xvtdivdp 125', 'RYW', X3); E('xxsldwi', 'XYWu8.2', X3(2)); E('xxsel', 'XYWZ', (60 << 26) | 0x30)
E('xxmrghd', 'XYW', X3(10)); E('xxmrgld', 'XYW', X3(10) | 0x300); E('xxspltd', 'XVI', X3(10)); E('xvmovdp', 'XV', X3(240)); E('xvmovsp', 'XV', X3(208))
many('''xscvdpuxws 72 xsrdpi 73 xsrsqrtesp 10 xssqrtsp 11 xscvdpsxws 88 xsrdpiz 89 xsresp 26 xsrdpip 105 xsrsqrtedp 74 xssqrtdp 75 xsrdpim 121 xsredp 90 xsrdpic 107 xvcvspuxws 136 xvrspi 137 xvrsqrtesp 138 xvsqrtsp 139
xvcvspsxws 152 xvrspiz 153 xvresp 154 xvcvuxwsp 168 xvrspip 169 xvrspic 171 xvcvsxwsp 184 xvrspim 185 xvcvdpuxws 200 xvrdpi 201 xvrsqrtedp 202 xvsqrtdp 203 xvcvdpsxws 216 xvrdpiz 217 xvredp 218 xvcvuxwdp 232 xvrdpip 233 xvrdpic 235
xvcvsxwdp 248 xvrdpim 249 xscvdpsp 265 xscvdpspn 267 xsrsp 281 xscvuxdsp 296 xscvsxdsp 312 xscvdpuxds 328 xscvspdp 329 xscvspdpn 331 xscvdpsxds 344 xsabsdp 345 xscvuxddp 360 xsnabsdp 361 xscvsxddp 376 xsnegdp 377
xvcvspuxds 392 xvcvdpsp 393 xvcvspsxds 408 xvabssp 409 xvcvuxdsp 424 xvnabssp 425 xvcvsxdsp 440 xvnegsp 441 xvcvdpuxds 456 xvcvspdp 457 xvcvdpsxds 472 xvabsdp 473 xvcvuxddp 488 xvnabsdp 489 xvcvsxddp 504 xvnegdp 505''', 'XW', X2)
many('xstsqrtdp 106 xvtsqrtsp 170 xvtsqrtdp 234', 'RW', X2); E('xxspltw', 'XWu16.2', X2(164)); many('xxextractuw 165 xxinsertw 181', 'XWu16.4', X2); E('xxspltib', 'Xu11.8', p(60, 360)); E('lxvkq', 'Xu11.5', p(60, 360) | 31 << 16)
sub(X2(475), 'XW', 'xvxexpdp 0 xvxsigdp 1 xxbrh 7 xvxexpsp 8 xvxsigsp 9 xxbrw 15 xxbrd 23 xvcvhpsp 24 xvcvsphp 25 xxbrq 31 xvcvbf16spn 16 xvcvspbf16 17'); E('xvtlsbb', 'RW', X2(475) | 2 << 16)
sub(X2(347), 'XW', 'xscvhpdp 16 xscvdphp 17'); sub(X2(347), 'DW', 'xsxexpdp 0 xsxsigdp 1'); E('xsiexpdp', 'XAB', p(60, 918)); many('xststdcdp 362 xststdcsp 298', 'RWu16.7', X2)
for n, k in (('xvtstdcsp', 13), ('xvtstdcdp', 15)): E(n, 'XWc7', (60 << 26) | (k << 7) | (5 << 3))
for n, k in (('xxgenpcvbm', 916), ('xxgenpcvhm', 917), ('xxgenpcvwm', 948), ('xxgenpcvdm', 949)): E(n, 'Xxu16.2', p(60, k))
Q = lambda k: p(63, k)
many('xsaddqp 4 xsmulqp 36 xssubqp 516 xsdivqp 548 xsmaddqp 388 xsmsubqp 420 xsnmaddqp 452 xsnmsubqp 484 xscpsgnqp 100 xscmpeqqp 68 xscmpgeqp 196 xscmpgtqp 228 xsmaxcqp 676 xsmincqp 740 xsiexpqp 868', 'vwx', Q)
many('xsaddqpo 4 xsmulqpo 36 xssubqpo 516 xsdivqpo 548 xsmaddqpo 388 xsmsubqpo 420 xsnmaddqpo 452 xsnmsubqpo 484', 'vwx', lambda k: Q(k) | 1)
many('xscmpoqp 132 xscmpuqp 644 xscmpexpqp 164', 'Rwx', Q); E('xststdcqp', 'Rxu16.7', Q(708)); sub(Q(804), 'vx', 'xsabsqp 0 xsxexpqp 2 xsnabsqp 8 xsnegqp 16 xsxsigqp 18 xssqrtqp 27'); E('xssqrtqpo', 'vx', Q(804) | 27 << 16 | 1)
sub(Q(836), 'vx', 'xscvqpuwz 1 xscvudqp 2 xscvqpswz 9 xscvsdqp 10 xscvqpudz 17 xscvqpdp 20 xscvdpqp 22 xscvqpsdz 25 xscvqpuqz 0 xscvuqqp 3 xscvqpsqz 8 xscvsqqp 11'); E('xscvqpdpo', 'vx', Q(836) | 20 << 16 | 1)
E('xsrqpi', 'u16.1vxu9.2', Q(5)); E('xsrqpix', 'u16.1vxu9.2', Q(5) | 1); E('xsrqpxp', 'u16.1vxu9.2', Q(37))
M = lambda k: p(31, k)
many('''lxsiwzx 12 lxsiwax 76 stxsiwx 140 lxvdsx 332 lxsspx 524 stxsspx 652 lxvwsx 364 lxvb16x 876 lxvh8x 812 stxvb16x 1004 stxvh8x 940 lxvl 269 lxvll 301 stxvl 397 stxvll 429 lxsibzx 781 lxsihzx 813 stxsibx 909 stxsihx 941
lxvrbx 13 lxvrhx 45 lxvrwx 77 lxvrdx 109 stxvrbx 141 stxvrhx 173 stxvrwx 205 stxvrdx 237 mtvsrdd 435''', 'XAB', M)
many('lxvpx 333 stxvpx 461', 'PAB', M); E('mfvsrld', 'AX', M(307)); E('mtvsrws', 'XA', M(403))
for n, k, f in (('mfvrd', 51, 'Av'), ('mfvrwz', 115, 'Av'), ('mtvrd', 179, 'vA'), ('mtvrwa', 211, 'vA'), ('mtvrwz', 243, 'vA')): E(n, f, M(k) | 1)
E('lxv', 'Tm16', p(61, 0) | 1); E('stxv', 'Tm16', p(61, 0) | 5); E('lxsd', 'vm4', p(57, 0) | 2); E('lxssp', 'vm4', p(57, 0) | 3); E('stxsd', 'vm4', p(61, 0) | 2); E('stxssp', 'vm4', p(61, 0) | 3); E('lxvp', 'Pm16', p(6, 0)); E('stxvp', 'Pm16', p(6, 0) | 1)

# ---------------------------------------------------------------- the matrix unit
GER = lambda k: (59 << 26) | (k << 3)
for text, form, mask in (('xvi8ger4 3 xvi8ger4pp 2 xvi8ger4spp 99', 'YW', 'u36.4u32.4u44.4'), ('xvi16ger2 75 xvi16ger2pp 107 xvi16ger2s 43 xvi16ger2spp 42 xvbf16ger2 51 xvbf16ger2pp 50 xvbf16ger2np 114 xvbf16ger2pn 178 xvbf16ger2nn 242 xvf16ger2 19 xvf16ger2pp 18 xvf16ger2np 82 xvf16ger2pn 146 xvf16ger2nn 210', 'YW', 'u36.4u32.4u46.2'),
                         ('xvi4ger8 35 xvi4ger8pp 34', 'YW', 'u36.4u32.4u40.8'), ('xvf32ger 27 xvf32gerpp 26 xvf32gernp 90 xvf32gerpn 154 xvf32gernn 218', 'YW', 'u36.4u32.4'), ('xvf64ger 59 xvf64gerpp 58 xvf64gernp 122 xvf64gerpn 186 xvf64gernn 250', 'QW', 'u36.4u34.2')):
    many(text, 'G' + form, GER)
    t = text.split()
    for n, k in zip(t[::2], t[1::2]): E('pm' + n, 'G' + form + mask, (0x07900000 << 32) | GER(int(k)))
E('xxmfacc', 'G', M(177)); E('xxmtacc', 'G', M(177) | 1 << 16); E('xxsetaccz', 'G', M(177) | 3 << 16)

# ---------------------------------------------------------------- with a prefix
MLS, LS8, RR8 = 0x06000000 << 32, 0x04000000 << 32, 0x05000000 << 32
for n, k, w, f in (('plbz', 34, MLS, 'D'), ('plhz', 40, MLS, 'D'), ('plha', 42, MLS, 'D'), ('plwz', 32, MLS, 'D'), ('plwa', 41, LS8, 'D'), ('pld', 57, LS8, 'D'), ('pstb', 38, MLS, 'D'), ('psth', 44, MLS, 'D'), ('pstw', 36, MLS, 'D'), ('pstd', 61, LS8, 'D'),
                   ('plfs', 48, MLS, 'd'), ('plfd', 50, MLS, 'd'), ('pstfs', 52, MLS, 'd'), ('pstfd', 54, MLS, 'd'), ('plxsd', 42, LS8, 'v'), ('plxssp', 43, LS8, 'v'), ('pstxsd', 46, LS8, 'v'), ('pstxssp', 47, LS8, 'v'), ('plxv', 50, LS8, 't'), ('pstxv', 54, LS8, 't'), ('plxvp', 58, LS8, 'P'), ('pstxvp', 62, LS8, 'P')): E(n, f + 'M', w | p(k, 0))
E('paddi', 'DANo', MLS | p(14, 0)); E('pli', 'DN', MLS | p(14, 0)); E('pla', 'DL', MLS | p(14, 0)); E('psubi', 'DAn', MLS | p(14, 0))
E('xxspltiw', 'Si', RR8 | p(32, 0) | 3 << 17); E('xxspltidp', 'Si', RR8 | p(32, 0) | 2 << 17); E('xxsplti32dx', 'Su17.1i', RR8 | p(32, 0))
for k, s in enumerate('bhwd'): E('xxblendv' + s, 'XYWZ', RR8 | p(33, 0) | k << 4)
E('xxpermx', 'XYWZu32.3', RR8 | p(34, 0)); E('xxeval', 'XYWZu32.8', RR8 | p(34, 0) | 1 << 4)

# ---------------------------------------------------------------- decimal numbers
for s, o, a, b, d in (('', 59, 'a', 'b', 'd'), ('q', 63, 'F', 'H', 'E')):
    D = lambda k, o=o: p(o, k)
    def dot(n, form, w): E(n + s, form, w); E(n + s + '.', form, w | 1)
    for n, k in (('dadd', 2), ('dsub', 514), ('dmul', 34), ('ddiv', 546)): dot(n, d + a + b, D(k))
    dot('diex', d + 'a' + b, D(866)); dot('dqua', d + a + b + 'u9.2', D(3)); dot('drrnd', d + 'a' + b + 'u9.2', D(35)); dot('dquai', 's16.5' + d + b + 'u9.2', D(67)); dot('drintx', 'u16.1' + d + b + 'u9.2', D(99)); dot('drintn', 'u16.1' + d + b + 'u9.2', D(227))
    dot('dctfix', 'd' + b, D(290)); dot('dxex', 'd' + b, D(354)); dot('ddedpd', 'u19.2' + d + b, D(322)); dot('denbcd', 'u20.1' + d + b, D(834)); dot('dscli', d + a + 'u10.6', D(66)); dot('dscri', d + a + 'u10.6', D(98)); dot('dcffix', d + 'b', D(802))
    for n, k in (('dcmpu', 642), ('dcmpo', 130), ('dtstex', 162)): E(n + s, 'R' + a + b, D(k))
    E('dtstsf' + s, 'Ra' + b, D(674)); E('dtstsfi' + s, 'Ru16.6' + b, D(675)); E('dtstdc' + s, 'R' + a + 'u10.6', D(194)); E('dtstdg' + s, 'R' + a + 'u10.6', D(226))
for n, f, w in (('dctdp', 'db', p(59, 258)), ('dctqpq', 'Eb', p(63, 258)), ('drsp', 'db', p(59, 770)), ('drdpq', 'EH', p(63, 770))): E(n, f, w); E(n + '.', f, w | 1)
E('dcffixqq', 'Ex', p(63, 994)); E('dctfixqq', 'vH', p(63, 994) | 1 << 16)

# ---------------------------------------------------------------- general registers and the system
for n, k, f in (('addco', 522, 'DAB'), ('addeo', 650, 'DAB'), ('subfco', 520, 'DAB'), ('subfeo', 648, 'DAB'), ('addmeo', 746, 'DA'), ('subfmeo', 744, 'DA'), ('addzeo', 714, 'DA'), ('subfzeo', 712, 'DA'), ('nego', 616, 'DA'), ('mullwo', 747, 'DAB'), ('mulldo', 745, 'DAB'), ('divwo', 1003, 'DAB'),
                ('divwuo', 971, 'DAB'), ('divdo', 1001, 'DAB'), ('divduo', 969, 'DAB'), ('divweo', 939, 'DAB'), ('divweuo', 907, 'DAB'), ('divdeo', 937, 'DAB'), ('divdeuo', 905, 'DAB')): E(n, f, M(k)); E(n + '.', f, M(k) | 1)
many('cfuged 220 pdepd 156 pextd 188 cntlzdm 59 cnttzdm 571', 'ADB', M); many('brh 219 brw 155 brd 187 cbcdtd 314 cdtbcd 282', 'AD', M); E('addg6s', 'DAB', M(74))
many('setbc 384 setbcr 416 setnbc 448 setnbcr 480', 'Dq', M); E('cmprb', 'Ru21.1AB', M(192)); E('cmpeqb', 'RAB', M(224)); E('extswsli', 'ADz', M(890)); E('extswsli.', 'ADz', M(890) | 1)
E('darn', 'Du16.2', M(755)); E('copy', 'AB', M(774) | 1 << 21); E('paste.', 'AB', M(902) | 1 | 1 << 21)
E('cpabort', '', M(838)); E('mcrxrx', 'R', M(576)); many('lwat 582 ldat 614 stwat 710 stdat 742', 'DAu11.5', M)
E('addpcis', 'Dk', p(19, 2)); E('mtvsrbmi', 'vK', (4 << 26) | 20); E('xnop', '', 26 << 26); E('lq', 'Dm16', 56 << 26);
many('dcbt 278 dcbtst 246', 'AB?u21.5', M); many('dcbtct 278 dcbtds 278 dcbtstct 246 dcbtstds 246', 'ABu21.5', M); E('dcbtt', 'AB', M(278) | 16 << 21); E('dcbtstt', 'AB', M(246) | 16 << 21); E('dcbf', 'AB?u21.3', M(86)); many('icbiep 991 dcbfep 127 dcbstep 63 dcbzep 1023', 'AB', M)
many('lfdepx 607 stfdepx 735', 'dAB', M); many('lfdpx 791 stfdpx 919', 'EAB', M); E('lfdp', 'Em4', p(57, 0)); E('stfdp', 'Em4', p(61, 0)); E('mfbhrbe', 'Du11.10', M(302)); E('clrbhrb', '', M(430))
for n, k in (('dcbfl', 1), ('dcbflp', 3), ('dcbfps', 4), ('dcbstps', 6)): E(n, 'AB', M(86) | k << 21)
E('sync', '?u21.3?u16.2', M(598))
for n, k in (('phwsync', 4 << 21), ('plwsync', 5 << 21), ('stncisync', 0x210000), ('stcisync', 2 << 16), ('stsync', 3 << 16)): E(n, '', M(598) | k)
E('wait', '?u21.2?u16.2', M(30)); E('waitrsv', '', M(30) | 1 << 21); E('pause_short', '', M(30) | 2 << 21); E('tlbie', 'B?D?u18.2?u17.1?u16.1', M(306)); E('tlbiel', 'B?D?u18.2?u17.1?u16.1', M(274)); E('tlbld', 'B', M(978)); E('tlbli', 'B', M(1010)); E('mfpmr', 'DO', M(334)); E('mtpmr', 'OD', M(462))
E('lnia', 'D', p(19, 2)); E('mffsce', 'd', p(63, 583) | 1 << 16); E('mffscrn', 'db', p(63, 583) | 22 << 16); E('mffscrni', 'du11.2', p(63, 583) | 23 << 16); E('mffscdrn', 'db', p(63, 583) | 20 << 16); E('mffscdrni', 'du11.3', p(63, 583) | 21 << 16); E('mffsl', 'd', p(63, 583) | 24 << 16)
many('lbzcix 853 lhzcix 821 lwzcix 789 ldcix 885 stbcix 981 sthcix 949 stwcix 917 stdcix 1013 lbepx 95 lhepx 287 lwepx 31 stbepx 223 sthepx 415 stwepx 159', 'DAB', M)
for n, k in (('hashst', 722), ('hashchk', 754), ('hashstp', 658), ('hashchkp', 690)): E(n, 'Bh', M(k))
E('stop', '', p(19, 370)); E('doze', '', p(19, 402)); E('nap', '', p(19, 434)); E('sleep', '', p(19, 466)); E('rfci', '', p(19, 51)); E('rfdi', '', p(19, 39)); E('rfmci', '', p(19, 38)); E('hrfid', '', p(19, 274)); E('rfscv', '', p(19, 82)); E('rfebb', 'u11.1', p(19, 146)); E('scv', 'u5.7', p(17, 0) | 1); E('attn', '', 0x200)
E('ftdiv', 'Rab', p(63, 128)); E('ftsqrt', 'Rb', p(63, 160)); E('mfmsr', 'D', M(83)); E('mtsr', 'u16.4D', M(210)); E('mfsr', 'Du16.4', M(595)); E('mtsrin', 'DB', M(242)); E('mfsrin', 'DB', M(659)); E('tlbia', '', M(370)); E('tlbsync', '', M(566))
E('slbia', '?u21.3', M(498)); E('slbie', 'B', M(434)); E('slbmte', 'DB', M(402)); E('slbmfee', 'DB', M(915)); E('slbmfev', 'DB', M(851)); E('slbfee.', 'DB', M(979) | 1); E('slbsync', '', M(338)); E('slbieg', 'DB', M(466))
E('msgsync', '', M(886)); many('msgsnd 206 msgclr 238 msgsndp 142 msgclrp 174', 'B', M); E('wrteei', 'u15.1', M(163)); E('wrtee', 'D', M(131)); E('mbar', '?u21.5', M(854)); E('dci', '?u21.4', M(454)); E('ici', '?u21.4', M(966)); E('dccci', 'AB', M(454)); E('iccci', 'AB', M(966)); E('icbt', 'u21.4AB', M(22)); E('dcba', 'AB', M(758)); E('dcbzl', 'AB', M(1014) | 1 << 21)
E('tbegin.', 'u21.1', M(654) | 1); E('tend.', 'u25.1', M(686) | 1); E('tendall.', '', M(686) | 1 | 1 << 25); E('tabort.', 'A', M(910) | 1); E('tcheck', 'R', M(718)); E('tsr.', 'u21.1', M(750) | 1); E('tsuspend.', '', M(750) | 1); E('tresume.', '', M(750) | 1 | 1 << 21); E('treclaim.', 'A', M(942) | 1); E('trechkpt.', '', M(1006) | 1)
E('tabortwc.', 'u21.5AB', M(782) | 1); E('tabortdc.', 'u21.5AB', M(814) | 1); E('tabortwci.', 'u21.5As11.5', M(846) | 1); E('tabortdci.', 'u21.5As11.5', M(878) | 1)

if __name__ == '__main__':
    T.sort()
    out = '''//! AltiVec, VSX, the matrix unit, decimal numbers and what else powerpc.sig lacks.
//!
//! Made by tools/gen_powerpc_table.py, which holds them as the manual writes them. Change the script,
//! not this file.

/// `form`: the operands, see powerpc_more.sig. A word of more than 32 bits has a prefix.
pub const Row = struct { name: []const u8, form: []const u8, word: u64 };

/// Sorted by name; each has one form.
pub const rows = [_]Row{
'''
    for n, f, w in T: out += f'    .{{ .name = "{n}", .form = "{f}", .word = 0x{w:08x} }},\n'
    open(sys.argv[1], 'w', newline='\n').write(out + '};\n')
    print(len(T), 'rows')
