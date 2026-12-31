//! Known encodings of the instructions of RISC-V beyond the base, one a line: the bytes and the text.
//! Plain data; the bytes were checked against another assembler.

pub const rv64 =
    \\33a5fa21 sh1add a0, s5, t6
    \\b3432621 sh2add t2, a2, s2
    \\b3ef9020 sh3add t6, ra, s1
    \\3b85fa09 add.uw a0, s5, t6
    \\bb232621 sh1add.uw t2, a2, s2
    \\bbcf9020 sh2add.uw t6, ra, s1
    \\3be5fa21 sh3add.uw a0, s5, t6
    \\b3732641 andn t2, a2, s2
    \\b3ef9040 orn t6, ra, s1
    \\33c5fa41 xnor a0, s5, t6
    \\b363260b max t2, a2, s2
    \\b3ff900a maxu t6, ra, s1
    \\33c5fa0b min a0, s5, t6
    \\b353260b minu t2, a2, s2
    \\b39f9060 rol t6, ra, s1
    \\3b95fa61 rolw a0, s5, t6
    \\b313260b clmul t2, a2, s2
    \\b3af900a clmulr t6, ra, s1
    \\33b5fa0b clmulh a0, s5, t6
    \\b3432609 pack t2, a2, s2
    \\b3ff9008 packh t6, ra, s1
    \\3bc5fa09 packw a0, s5, t6
    \\b3232629 xperm4 t2, a2, s2
    \\b3cf9028 xperm8 t6, ra, s1
    \\33d5fa0f czero.eqz a0, s5, t6
    \\b373260f czero.nez t2, a2, s2
    \\b3df9060 ror t6, ra, s1
    \\13d50a60 ror a0, s5, 0
    \\9353f661 rori t2, a2, 31
    \\b39f9048 bclr t6, ra, s1
    \\13950a48 bclr a0, s5, 0
    \\9313f649 bclri t2, a2, 31
    \\b3df9048 bext t6, ra, s1
    \\13d50a48 bext a0, s5, 0
    \\9353f649 bexti t2, a2, 31
    \\b39f9068 binv t6, ra, s1
    \\13950a68 binv a0, s5, 0
    \\9313f669 binvi t2, a2, 31
    \\b39f9028 bset t6, ra, s1
    \\13950a28 bset a0, s5, 0
    \\9313f629 bseti t2, a2, 31
    \\bbdf9060 rorw t6, ra, s1
    \\1bd50a60 rorw a0, s5, 0
    \\9b53f661 roriw t2, a2, 31
    \\9b9ff00b slli.uw t6, ra, 63
    \\13950a60 clz a0, s5
    \\93131660 ctz t2, a2
    \\939f2060 cpop t6, ra
    \\1b950a60 clzw a0, s5
    \\9b131660 ctzw t2, a2
    \\9b9f2060 cpopw t6, ra
    \\13d57a28 orc.b a0, s5
    \\9353866b rev8 t2, a2
    \\13d57a68 brev8 a0, s5
    \\3385fa3b aes64ds a0, s5, t6
    \\b303263f aes64dsm t2, a2, s2
    \\b38f9032 aes64es t6, ra, s1
    \\3385fa37 aes64esm a0, s5, t6
    \\b303267f aes64ks2 t2, a2, s2
    \\939f3031 aes64ks1i t6, ra, 3
    \\13950a30 aes64im a0, s5
    \\b38f9070 sm4ed t6, ra, s1, 1
    \\3385fa35 sm4ks a0, s5, t6, 0
    \\93130610 sha256sum0 t2, a2
    \\939f1010 sha256sum1 t6, ra
    \\13952a10 sha256sig0 a0, s5
    \\93133610 sha256sig1 t2, a2
    \\939f4010 sha512sum0 t6, ra
    \\13955a10 sha512sum1 a0, s5
    \\93136610 sha512sig0 t2, a2
    \\939f7010 sha512sig1 t6, ra
    \\13958a10 sm3p0 a0, s5
    \\93139610 sm3p1 t2, a2
    \\d3cf9004 fadd.h f31, f1, f9, rmm
    \\53f5fa0d fsub.h f10, f21, f31
    \\d3132615 fmul.h f7, f12, f18, rtz
    \\d3cf901c fdiv.h f31, f1, f9, rmm
    \\53f50a5c fsqrt.h f10, f21
    \\d3032625 fsgnj.h f7, f12, f18
    \\d39f9024 fsgnjn.h f31, f1, f9
    \\53a5fa25 fsgnjx.h f10, f21, f31
    \\d303262d fmin.h f7, f12, f18
    \\d39f902c fmax.h f31, f1, f9
    \\53855a25 fmv.h f10, f21
    \\d313c624 fneg.h f7, f12
    \\d3af1024 fabs.h f31, f1
    \\53a5faa5 feq.h a0, f21, f31
    \\d31326a5 flt.h t2, f12, f18
    \\d38f90a4 fle.h t6, f1, f9
    \\53950ae4 fclass.h a0, f21
    \\c31326e5 fmadd.h f7, f12, f18, f28, rtz
    \\c7cf9084 fmsub.h f31, f1, f9, f16, rmm
    \\4bf5fa2d fnmsub.h f10, f21, f31, f5
    \\cf1326e5 fnmadd.h f7, f12, f18, f28, rtz
    \\d3cf00c4 fcvt.w.h t6, f1, rmm
    \\53f50ad4 fcvt.h.w f10, s5
    \\d31316c4 fcvt.wu.h t2, f12, rtz
    \\d3cf10d4 fcvt.h.wu f31, ra, rmm
    \\53f52ac4 fcvt.l.h a0, f21
    \\d31326d4 fcvt.h.l f7, a2, rtz
    \\d3cf30c4 fcvt.lu.h t6, f1, rmm
    \\53f53ad4 fcvt.h.lu f10, s5
    \\8713067e flh f7, 2016(a2)
    \\27909080 fsh f9, -2048(ra)
    \\53f5fa07 fadd.q f10, f21, f31
    \\d313260f fsub.q f7, f12, f18, rtz
    \\d3cf9016 fmul.q f31, f1, f9, rmm
    \\53f5fa1f fdiv.q f10, f21, f31
    \\d313065e fsqrt.q f7, f12, rtz
    \\d38f9026 fsgnj.q f31, f1, f9
    \\5395fa27 fsgnjn.q f10, f21, f31
    \\d3232627 fsgnjx.q f7, f12, f18
    \\d38f902e fmin.q f31, f1, f9
    \\5395fa2f fmax.q f10, f21, f31
    \\d303c626 fmv.q f7, f12
    \\d39f1026 fneg.q f31, f1
    \\53a55a27 fabs.q f10, f21
    \\d32326a7 feq.q t2, f12, f18
    \\d39f90a6 flt.q t6, f1, f9
    \\5385faa7 fle.q a0, f21, f31
    \\d31306e6 fclass.q t2, f12
    \\c3cf9086 fmadd.q f31, f1, f9, f16, rmm
    \\47f5fa2f fmsub.q f10, f21, f31, f5
    \\cb1326e7 fnmsub.q f7, f12, f18, f28, rtz
    \\cfcf9086 fnmadd.q f31, f1, f9, f16, rmm
    \\53f50ac6 fcvt.w.q a0, f21
    \\d30306d6 fcvt.q.w f7, a2
    \\d3cf10c6 fcvt.wu.q t6, f1, rmm
    \\53851ad6 fcvt.q.wu f10, s5
    \\d31326c6 fcvt.l.q t2, f12, rtz
    \\d38f20d6 fcvt.q.l f31, ra
    \\53f53ac6 fcvt.lu.q a0, f21
    \\d30336d6 fcvt.q.lu f7, a2
    \\87cf0080 flq f31, -2048(ra)
    \\27c0fa01 fsq f31, 0(s5)
    \\d30306e4 fmv.x.h t2, f12
    \\d38f00f4 fmv.h.x f31, ra
    \\53852a40 fcvt.s.h f10, f21
    \\d3130644 fcvt.h.s f7, f12, rtz
    \\d38f2042 fcvt.d.h f31, f1
    \\53f51a44 fcvt.h.d f10, f21
    \\d3138644 fcvt.bf16.s f7, f12, rtz
    \\d38f6040 fcvt.s.bf16 f31, f1
    \\53f53a40 fcvt.s.q f10, f21
    \\d3133642 fcvt.d.q f7, f12, rtz
    \\d38f0046 fcvt.q.s f31, f1
    \\53851a46 fcvt.q.d f10, f21
    \\d3031ff0 fli.s f7, inf
    \\d3af9028 fminm.s f31, f1, f9
    \\53b5fa29 fmaxm.s f10, f21, f31
    \\d3134640 fround.s f7, f12, rtz
    \\d3cf5040 froundnx.s f31, f1, rmm
    \\53c5faa1 fleq.s a0, f21, f31
    \\d35326a1 fltq.s t2, f12, f18
    \\d3cf90a0 fgeq.s t6, f9, f1
    \\53d5faa1 fgtq.s a0, f31, f21
    \\d31326a1 fgt.s t2, f18, f12
    \\d38f90a0 fge.s t6, f9, f1
    \\530510f2 fli.d f10, -1.0
    \\d323262b fminm.d f7, f12, f18
    \\d3bf902a fmaxm.d f31, f1, f9
    \\53f54a42 fround.d f10, f21
    \\d3135642 froundnx.d f7, f12, rtz
    \\d3cf90a2 fleq.d t6, f1, f9
    \\53d5faa3 fltq.d a0, f21, f31
    \\d34326a3 fgeq.d t2, f18, f12
    \\d3df90a2 fgtq.d t6, f9, f1
    \\5395faa3 fgt.d a0, f31, f21
    \\d30326a3 fge.d t2, f18, f12
    \\d38f16f4 fli.h f31, 0.625
    \\53a5fa2d fminm.h f10, f21, f31
    \\d333262d fmaxm.h f7, f12, f18
    \\d3cf4044 fround.h f31, f1, rmm
    \\53f55a44 froundnx.h f10, f21
    \\d34326a5 fleq.h t2, f12, f18
    \\d3df90a4 fltq.h t6, f1, f9
    \\53c5faa5 fgeq.h a0, f31, f21
    \\d35326a5 fgtq.h t2, f18, f12
    \\d39f90a4 fgt.h t6, f9, f1
    \\5385faa5 fge.h a0, f31, f21
    \\d3031ff6 fli.q f7, inf
    \\d3af902e fminm.q f31, f1, f9
    \\53b5fa2f fmaxm.q f10, f21, f31
    \\d3134646 fround.q f7, f12, rtz
    \\d3cf5046 froundnx.q f31, f1, rmm
    \\53c5faa7 fleq.q a0, f21, f31
    \\d35326a7 fltq.q t2, f12, f18
    \\d3cf90a6 fgeq.q t6, f9, f1
    \\53d5faa7 fgtq.q a0, f31, f21
    \\d31326a7 fgt.q t2, f18, f12
    \\d38f90a6 fge.q t6, f9, f1
    \\53958ac2 fcvtmod.w.d a0, f21, rtz
    \\53851ae6 fmvh.x.q a0, f21
    \\d30326b7 fmvp.q.x f7, a2, s2
    \\0fa00000 cbo.inval (ra)
    \\0fa01a00 cbo.clean (s5)
    \\0f202600 cbo.flush (a2)
    \\0fa04000 cbo.zero (ra)
    \\13e00a00 prefetch.i 0(s5)
    \\1360167e prefetch.r 2016(a2)
    \\13e03080 prefetch.w -2048(ra)
    \\7300d000 wrs.nto
    \\7300d001 wrs.sto
    \\73000018 sfence.w.inval
    \\73001018 sfence.inval.ir
    \\73002070 mnret
    \\7300207b dret
    \\33002000 ntl.p1
    \\33003000 ntl.pall
    \\33004000 ntl.s1
    \\33005000 ntl.all
    \\73000022 hfence.vvma
    \\73800022 hfence.vvma ra
    \\7380fa23 hfence.vvma s5, t6
    \\73000062 hfence.gvma
    \\73800062 hfence.gvma ra
    \\7380fa63 hfence.gvma s5, t6
    \\73002627 hinval.vvma a2, s2
    \\73809066 hinval.gvma ra, s1
    \\7380fa17 sinval.vma s5, t6
    \\f3430660 hlv.b t2, (a2)
    \\f3cf1060 hlv.bu t6, (ra)
    \\73c50a64 hlv.h a0, (s5)
    \\f3431664 hlv.hu t2, (a2)
    \\f3cf0068 hlv.w t6, (ra)
    \\73c51a68 hlv.wu a0, (s5)
    \\f343066c hlv.d t2, (a2)
    \\f3cf3064 hlvx.hu t6, (ra)
    \\73c53a68 hlvx.wu a0, (s5)
    \\73402663 hsv.b s2, (a2)
    \\73c09066 hsv.h s1, (ra)
    \\73c0fa6b hsv.w t6, (s5)
    \\7340266f hsv.d s2, (a2)
    \\f3cfc081 mop.r.0 t6, ra
    \\73c5da81 mop.r.1 a0, s5
    \\f343e681 mop.r.2 t2, a2
    \\f3cff081 mop.r.3 t6, ra
    \\73c5ca85 mop.r.4 a0, s5
    \\f343d685 mop.r.5 t2, a2
    \\f3cfe085 mop.r.6 t6, ra
    \\73c5fa85 mop.r.7 a0, s5
    \\f343c689 mop.r.8 t2, a2
    \\f3cfd089 mop.r.9 t6, ra
    \\73c5ea89 mop.r.10 a0, s5
    \\f343f689 mop.r.11 t2, a2
    \\f3cfc08d mop.r.12 t6, ra
    \\73c5da8d mop.r.13 a0, s5
    \\f343e68d mop.r.14 t2, a2
    \\f3cff08d mop.r.15 t6, ra
    \\73c5cac1 mop.r.16 a0, s5
    \\f343d6c1 mop.r.17 t2, a2
    \\f3cfe0c1 mop.r.18 t6, ra
    \\73c5fac1 mop.r.19 a0, s5
    \\f343c6c5 mop.r.20 t2, a2
    \\f3cfd0c5 mop.r.21 t6, ra
    \\73c5eac5 mop.r.22 a0, s5
    \\f343f6c5 mop.r.23 t2, a2
    \\f3cfc0c9 mop.r.24 t6, ra
    \\73c5dac9 mop.r.25 a0, s5
    \\f343e6c9 mop.r.26 t2, a2
    \\f3cff0c9 mop.r.27 t6, ra
    \\73c5cacd mop.r.28 a0, s5
    \\f343d6cd mop.r.29 t2, a2
    \\f3cfe0cd mop.r.30 t6, ra
    \\73c5facd mop.r.31 a0, s5
    \\f3432683 mop.rr.0 t2, a2, s2
    \\f3cf9086 mop.rr.1 t6, ra, s1
    \\73c5fa8b mop.rr.2 a0, s5, t6
    \\f343268f mop.rr.3 t2, a2, s2
    \\f3cf90c2 mop.rr.4 t6, ra, s1
    \\73c5fac7 mop.rr.5 a0, s5, t6
    \\f34326cb mop.rr.6 t2, a2, s2
    \\f3cf90ce mop.rr.7 t6, ra, s1
    \\f34fc0cd ssrdp t6
    \\17000000 lpad 0
    \\af030634 lb.aq t2, (a2)
    \\af8f0036 lb.aqrl t6, (ra)
    \\2f80fa3b sb.rl t6, (s5)
    \\2f00263f sb.aqrl s2, (a2)
    \\af9f0034 lh.aq t6, (ra)
    \\2f950a36 lh.aqrl a0, (s5)
    \\2f10263b sh.rl s2, (a2)
    \\2f90903e sh.aqrl s1, (ra)
    \\2fa50a34 lw.aq a0, (s5)
    \\af230636 lw.aqrl t2, (a2)
    \\2fa0903a sw.rl s1, (ra)
    \\2fa0fa3f sw.aqrl t6, (s5)
    \\af330634 ld.aq t2, (a2)
    \\afbf0036 ld.aqrl t6, (ra)
    \\2fb0fa3b sd.rl t6, (s5)
    \\2f30263f sd.aqrl s2, (a2)
    \\b3af9000 sgt t6, s1, ra
    \\33b5fa01 sgtu a0, t6, s5
    \\73004010 sctrclr
    \\570c4800 vadd.vv v24, v4, v16, v0.t
    \\57044000 vadd.vv v8, v4, v0, v0.t
    \\57c44a02 vadd.vx v8, v4, s5
    \\57b44700 vadd.vi v8, v4, 15, v0.t
    \\570c4808 vsub.vv v24, v4, v16, v0.t
    \\57c44a0a vsub.vx v8, v4, s5
    \\5744460c vrsub.vx v8, v4, a2, v0.t
    \\57bc4f0c vrsub.vi v24, v4, -1, v0.t
    \\57044812 vminu.vv v8, v4, v16
    \\57444610 vminu.vx v8, v4, a2, v0.t
    \\570c4814 vmin.vv v24, v4, v16, v0.t
    \\57c44a16 vmin.vx v8, v4, s5
    \\57444614 vmin.vx v8, v4, a2, v0.t
    \\57044018 vmaxu.vv v8, v4, v0, v0.t
    \\57cc4018 vmaxu.vx v24, v4, ra, v0.t
    \\5704481e vmax.vv v8, v4, v16
    \\5744461c vmax.vx v8, v4, a2, v0.t
    \\570c4824 vand.vv v24, v4, v16, v0.t
    \\57044024 vand.vv v8, v4, v0, v0.t
    \\57c44a26 vand.vx v8, v4, s5
    \\57b44724 vand.vi v8, v4, 15, v0.t
    \\570c4828 vor.vv v24, v4, v16, v0.t
    \\57c44a2a vor.vx v8, v4, s5
    \\57b44728 vor.vi v8, v4, 15, v0.t
    \\570c482c vxor.vv v24, v4, v16, v0.t
    \\57c44a2e vxor.vx v8, v4, s5
    \\57b4472c vxor.vi v8, v4, 15, v0.t
    \\570c4830 vrgather.vv v24, v4, v16, v0.t
    \\57c44a32 vrgather.vx v8, v4, s5
    \\57444630 vrgather.vx v8, v4, a2, v0.t
    \\57b44f30 vrgather.vi v8, v4, 31, v0.t
    \\570c4838 vrgatherei16.vv v24, v4, v16, v0.t
    \\57c44a3a vslideup.vx v8, v4, s5
    \\57b44f38 vslideup.vi v8, v4, 31, v0.t
    \\57cc403c vslidedown.vx v24, v4, ra, v0.t
    \\5744463c vslidedown.vx v8, v4, a2, v0.t
    \\5734403e vslidedown.vi v8, v4, 0
    \\57044060 vmseq.vv v8, v4, v0, v0.t
    \\57cc4060 vmseq.vx v24, v4, ra, v0.t
    \\57344862 vmseq.vi v8, v4, -16
    \\57044064 vmsne.vv v8, v4, v0, v0.t
    \\57cc4064 vmsne.vx v24, v4, ra, v0.t
    \\57344866 vmsne.vi v8, v4, -16
    \\57044068 vmsltu.vv v8, v4, v0, v0.t
    \\57cc4068 vmsltu.vx v24, v4, ra, v0.t
    \\5704486e vmslt.vv v8, v4, v16
    \\5704406c vmslt.vv v8, v4, v0, v0.t
    \\5744466c vmslt.vx v8, v4, a2, v0.t
    \\570c4870 vmsleu.vv v24, v4, v16, v0.t
    \\57c44a72 vmsleu.vx v8, v4, s5
    \\57b44770 vmsleu.vi v8, v4, 15, v0.t
    \\570c4874 vmsle.vv v24, v4, v16, v0.t
    \\57044074 vmsle.vv v8, v4, v0, v0.t
    \\57c44a76 vmsle.vx v8, v4, s5
    \\57b44774 vmsle.vi v8, v4, 15, v0.t
    \\57cc4078 vmsgtu.vx v24, v4, ra, v0.t
    \\5734487a vmsgtu.vi v8, v4, -16
    \\5744467c vmsgt.vx v8, v4, a2, v0.t
    \\57bc4f7c vmsgt.vi v24, v4, -1, v0.t
    \\57044882 vsaddu.vv v8, v4, v16
    \\57444680 vsaddu.vx v8, v4, a2, v0.t
    \\57bc4f80 vsaddu.vi v24, v4, -1, v0.t
    \\57044886 vsadd.vv v8, v4, v16
    \\57044084 vsadd.vv v8, v4, v0, v0.t
    \\57444684 vsadd.vx v8, v4, a2, v0.t
    \\57bc4f84 vsadd.vi v24, v4, -1, v0.t
    \\5704488a vssubu.vv v8, v4, v16
    \\57444688 vssubu.vx v8, v4, a2, v0.t
    \\570c488c vssub.vv v24, v4, v16, v0.t
    \\5704408c vssub.vv v8, v4, v0, v0.t
    \\57c44a8e vssub.vx v8, v4, s5
    \\57044094 vsll.vv v8, v4, v0, v0.t
    \\57cc4094 vsll.vx v24, v4, ra, v0.t
    \\57344096 vsll.vi v8, v4, 0
    \\5704409c vsmul.vv v8, v4, v0, v0.t
    \\57cc409c vsmul.vx v24, v4, ra, v0.t
    \\570448a2 vsrl.vv v8, v4, v16
    \\574446a0 vsrl.vx v8, v4, a2, v0.t
    \\57bc48a0 vsrl.vi v24, v4, 17, v0.t
    \\570448a6 vsra.vv v8, v4, v16
    \\570440a4 vsra.vv v8, v4, v0, v0.t
    \\574446a4 vsra.vx v8, v4, a2, v0.t
    \\57bc48a4 vsra.vi v24, v4, 17, v0.t
    \\570448aa vssrl.vv v8, v4, v16
    \\574446a8 vssrl.vx v8, v4, a2, v0.t
    \\57bc48a8 vssrl.vi v24, v4, 17, v0.t
    \\57b44fa8 vssrl.vi v8, v4, 31, v0.t
    \\570448ae vssra.vv v8, v4, v16
    \\574446ac vssra.vx v8, v4, a2, v0.t
    \\57bc48ac vssra.vi v24, v4, 17, v0.t
    \\570448b2 vnsrl.wv v8, v4, v16
    \\574446b0 vnsrl.wx v8, v4, a2, v0.t
    \\57bc48b0 vnsrl.wi v24, v4, 17, v0.t
    \\570448b6 vnsra.wv v8, v4, v16
    \\574446b4 vnsra.wx v8, v4, a2, v0.t
    \\57bc48b4 vnsra.wi v24, v4, 17, v0.t
    \\570448ba vnclipu.wv v8, v4, v16
    \\570440b8 vnclipu.wv v8, v4, v0, v0.t
    \\574446b8 vnclipu.wx v8, v4, a2, v0.t
    \\57bc48b8 vnclipu.wi v24, v4, 17, v0.t
    \\570448be vnclip.wv v8, v4, v16
    \\574446bc vnclip.wx v8, v4, a2, v0.t
    \\57bc48bc vnclip.wi v24, v4, 17, v0.t
    \\57b44fbc vnclip.wi v8, v4, 31, v0.t
    \\57044806 vandn.vv v8, v4, v16
    \\57444604 vandn.vx v8, v4, a2, v0.t
    \\570c4854 vrol.vv v24, v4, v16, v0.t
    \\57c44a56 vrol.vx v8, v4, s5
    \\57044050 vror.vv v8, v4, v0, v0.t
    \\57cc4050 vror.vx v24, v4, ra, v0.t
    \\570448d6 vwsll.vv v8, v4, v16
    \\574446d4 vwsll.vx v8, v4, a2, v0.t
    \\57bc48d4 vwsll.vi v24, v4, 17, v0.t
    \\57344052 vror.vi v8, v4, 0
    \\57b44f54 vror.vi v8, v4, 63, v0.t
    \\570440c0 vwredsumu.vs v8, v4, v0, v0.t
    \\570c48c4 vwredsum.vs v24, v4, v16, v0.t
    \\57044840 vadc.vvm v8, v4, v16, v0
    \\57444640 vadc.vxm v8, v4, a2, v0
    \\57bc4f40 vadc.vim v24, v4, -1, v0
    \\57044844 vmadc.vvm v8, v4, v16, v0
    \\57044046 vmadc.vv v8, v4, v0
    \\57cc4044 vmadc.vxm v24, v4, ra, v0
    \\57c44a46 vmadc.vx v8, v4, s5
    \\57b44744 vmadc.vim v8, v4, 15, v0
    \\57bc4f46 vmadc.vi v24, v4, -1
    \\57044848 vsbc.vvm v8, v4, v16, v0
    \\57444648 vsbc.vxm v8, v4, a2, v0
    \\570c484c vmsbc.vvm v24, v4, v16, v0
    \\5704484e vmsbc.vv v8, v4, v16
    \\5744464c vmsbc.vxm v8, v4, a2, v0
    \\57cc404e vmsbc.vx v24, v4, ra
    \\5704485c vmerge.vvm v8, v4, v16, v0
    \\5704005e vmv.v.v v8, v0
    \\57cc405c vmerge.vxm v24, v4, ra, v0
    \\57c40a5e vmv.v.x v8, s5
    \\57b4475c vmerge.vim v8, v4, 15, v0
    \\57bc0f5e vmv.v.i v24, -1
    \\5734409e vmv1r.v v8, v4
    \\57b4409e vmv2r.v v8, v4
    \\57bc419e vmv4r.v v24, v4
    \\57244000 vredsum.vs v8, v4, v0, v0.t
    \\572c4804 vredand.vs v24, v4, v16, v0.t
    \\5724480a vredor.vs v8, v4, v16
    \\57244008 vredor.vs v8, v4, v0, v0.t
    \\5724400c vredxor.vs v8, v4, v0, v0.t
    \\572c4810 vredminu.vs v24, v4, v16, v0.t
    \\57244816 vredmin.vs v8, v4, v16
    \\57244018 vredmaxu.vs v8, v4, v0, v0.t
    \\572c481c vredmax.vs v24, v4, v16, v0.t
    \\5724401c vredmax.vs v8, v4, v0, v0.t
    \\57244822 vaaddu.vv v8, v4, v16
    \\57644620 vaaddu.vx v8, v4, a2, v0.t
    \\572c4824 vaadd.vv v24, v4, v16, v0.t
    \\57e44a26 vaadd.vx v8, v4, s5
    \\57244028 vasubu.vv v8, v4, v0, v0.t
    \\57ec4028 vasubu.vx v24, v4, ra, v0.t
    \\5724482e vasub.vv v8, v4, v16
    \\5764462c vasub.vx v8, v4, a2, v0.t
    \\572c4880 vdivu.vv v24, v4, v16, v0.t
    \\57e44a82 vdivu.vx v8, v4, s5
    \\57644680 vdivu.vx v8, v4, a2, v0.t
    \\57244084 vdiv.vv v8, v4, v0, v0.t
    \\57ec4084 vdiv.vx v24, v4, ra, v0.t
    \\5724488a vremu.vv v8, v4, v16
    \\57644688 vremu.vx v8, v4, a2, v0.t
    \\572c488c vrem.vv v24, v4, v16, v0.t
    \\5724408c vrem.vv v8, v4, v0, v0.t
    \\57e44a8e vrem.vx v8, v4, s5
    \\57244090 vmulhu.vv v8, v4, v0, v0.t
    \\57ec4090 vmulhu.vx v24, v4, ra, v0.t
    \\57244896 vmul.vv v8, v4, v16
    \\57644694 vmul.vx v8, v4, a2, v0.t
    \\572c4898 vmulhsu.vv v24, v4, v16, v0.t
    \\57e44a9a vmulhsu.vx v8, v4, s5
    \\5724409c vmulh.vv v8, v4, v0, v0.t
    \\57ec409c vmulh.vx v24, v4, ra, v0.t
    \\572448c2 vwaddu.vv v8, v4, v16
    \\572440c0 vwaddu.vv v8, v4, v0, v0.t
    \\576446c0 vwaddu.vx v8, v4, a2, v0.t
    \\572c48c4 vwadd.vv v24, v4, v16, v0.t
    \\57e44ac6 vwadd.vx v8, v4, s5
    \\572440c8 vwsubu.vv v8, v4, v0, v0.t
    \\57ec40c8 vwsubu.vx v24, v4, ra, v0.t
    \\576446c8 vwsubu.vx v8, v4, a2, v0.t
    \\572448ce vwsub.vv v8, v4, v16
    \\576446cc vwsub.vx v8, v4, a2, v0.t
    \\572c48e0 vwmulu.vv v24, v4, v16, v0.t
    \\57e44ae2 vwmulu.vx v8, v4, s5
    \\572440e8 vwmulsu.vv v8, v4, v0, v0.t
    \\57ec40e8 vwmulsu.vx v24, v4, ra, v0.t
    \\572448ee vwmul.vv v8, v4, v16
    \\576446ec vwmul.vx v8, v4, a2, v0.t
    \\572c4830 vclmul.vv v24, v4, v16, v0.t
    \\57e44a32 vclmul.vx v8, v4, s5
    \\57644630 vclmul.vx v8, v4, a2, v0.t
    \\57244034 vclmulh.vv v8, v4, v0, v0.t
    \\57ec4034 vclmulh.vx v24, v4, ra, v0.t
    \\572448d2 vwaddu.wv v8, v4, v16
    \\576446d0 vwaddu.wx v8, v4, a2, v0.t
    \\572c48d4 vwadd.wv v24, v4, v16, v0.t
    \\572440d4 vwadd.wv v8, v4, v0, v0.t
    \\57e44ad6 vwadd.wx v8, v4, s5
    \\572440d8 vwsubu.wv v8, v4, v0, v0.t
    \\57ec40d8 vwsubu.wx v24, v4, ra, v0.t
    \\572448de vwsub.wv v8, v4, v16
    \\576446dc vwsub.wx v8, v4, a2, v0.t
    \\572c48a4 vmadd.vv v24, v16, v4, v0.t
    \\57e44aa6 vmadd.vx v8, s5, v4
    \\572440ac vnmsub.vv v8, v0, v4, v0.t
    \\57ec40ac vnmsub.vx v24, ra, v4, v0.t
    \\572448b6 vmacc.vv v8, v16, v4
    \\572440b4 vmacc.vv v8, v0, v4, v0.t
    \\576446b4 vmacc.vx v8, a2, v4, v0.t
    \\572c48bc vnmsac.vv v24, v16, v4, v0.t
    \\57e44abe vnmsac.vx v8, s5, v4
    \\572440f0 vwmaccu.vv v8, v0, v4, v0.t
    \\57ec40f0 vwmaccu.vx v24, ra, v4, v0.t
    \\576446f0 vwmaccu.vx v8, a2, v4, v0.t
    \\572448f6 vwmacc.vv v8, v16, v4
    \\576446f4 vwmacc.vx v8, a2, v4, v0.t
    \\572c48fc vwmaccsu.vv v24, v16, v4, v0.t
    \\57e44afe vwmaccsu.vx v8, s5, v4
    \\576446f8 vwmaccus.vx v8, a2, v4, v0.t
    \\57ec4038 vslide1up.vx v24, v4, ra, v0.t
    \\57e44a3e vslide1down.vx v8, v4, s5
    \\5724405e vcompress.vm v8, v4, v0
    \\d72f4042 vmv.x.s t6, v4
    \\57254842 vcpop.m a0, v4
    \\d7234840 vcpop.m t2, v4, v0.t
    \\d7a34840 vfirst.m t2, v4, v0.t
    \\d72f4840 vpopc.m t6, v4, v0.t
    \\57e40a42 vmv.s.x v8, s5
    \\57244148 vzext.vf8 v8, v4, v0.t
    \\57ac4148 vsext.vf8 v24, v4, v0.t
    \\57a44148 vsext.vf8 v8, v4, v0.t
    \\5724424a vzext.vf4 v8, v4
    \\57a44248 vsext.vf4 v8, v4, v0.t
    \\572c4348 vzext.vf2 v24, v4, v0.t
    \\57a4434a vsext.vf2 v8, v4
    \\57244448 vbrev8.v v8, v4, v0.t
    \\57ac4448 vrev8.v v24, v4, v0.t
    \\5724454a vbrev.v v8, v4
    \\57244648 vclz.v v8, v4, v0.t
    \\57ac4648 vctz.v v24, v4, v0.t
    \\5724474a vcpop.v v8, v4
    \\57244748 vcpop.v v8, v4, v0.t
    \\57a44050 vmsbf.m v8, v4, v0.t
    \\572c4150 vmsof.m v24, v4, v0.t
    \\57a44152 vmsif.m v8, v4
    \\57244850 viota.m v8, v4, v0.t
    \\57ac0850 vid.v v24, v0.t
    \\57a40850 vid.v v8, v0.t
    \\57244862 vmandn.mm v8, v4, v16
    \\57244066 vmand.mm v8, v4, v0
    \\572c486a vmor.mm v24, v4, v16
    \\5724486e vmxor.mm v8, v4, v16
    \\57244072 vmorn.mm v8, v4, v0
    \\572c4876 vmnand.mm v24, v4, v16
    \\5724487a vmnor.mm v8, v4, v16
    \\5724407e vmxnor.mm v8, v4, v0
    \\572c4862 vmandnot.mm v24, v4, v16
    \\57244872 vmornot.mm v8, v4, v16
    \\57144000 vfadd.vv v8, v4, v0, v0.t
    \\57dc4000 vfadd.vf v24, v4, f1, v0.t
    \\5714480a vfsub.vv v8, v4, v16
    \\57544608 vfsub.vf v8, v4, f12, v0.t
    \\571c4810 vfmin.vv v24, v4, v16, v0.t
    \\57144010 vfmin.vv v8, v4, v0, v0.t
    \\57d44a12 vfmin.vf v8, v4, f21
    \\57144018 vfmax.vv v8, v4, v0, v0.t
    \\57dc4018 vfmax.vf v24, v4, f1, v0.t
    \\57144822 vfsgnj.vv v8, v4, v16
    \\57544620 vfsgnj.vf v8, v4, f12, v0.t
    \\571c4824 vfsgnjn.vv v24, v4, v16, v0.t
    \\57d44a26 vfsgnjn.vf v8, v4, f21
    \\57144028 vfsgnjx.vv v8, v4, v0, v0.t
    \\57dc4028 vfsgnjx.vf v24, v4, f1, v0.t
    \\57d44a3a vfslide1up.vf v8, v4, f21
    \\57544638 vfslide1up.vf v8, v4, f12, v0.t
    \\5754463c vfslide1down.vf v8, v4, f12, v0.t
    \\571c4860 vmfeq.vv v24, v4, v16, v0.t
    \\57d44a62 vmfeq.vf v8, v4, f21
    \\57144064 vmfle.vv v8, v4, v0, v0.t
    \\57dc4064 vmfle.vf v24, v4, f1, v0.t
    \\57544664 vmfle.vf v8, v4, f12, v0.t
    \\5714486e vmflt.vv v8, v4, v16
    \\5754466c vmflt.vf v8, v4, f12, v0.t
    \\571c4870 vmfne.vv v24, v4, v16, v0.t
    \\57d44a72 vmfne.vf v8, v4, f21
    \\57544674 vmfgt.vf v8, v4, f12, v0.t
    \\57dc407c vmfge.vf v24, v4, f1, v0.t
    \\57144882 vfdiv.vv v8, v4, v16
    \\57544680 vfdiv.vf v8, v4, f12, v0.t
    \\57dc4084 vfrdiv.vf v24, v4, f1, v0.t
    \\57144892 vfmul.vv v8, v4, v16
    \\57144090 vfmul.vv v8, v4, v0, v0.t
    \\57544690 vfmul.vf v8, v4, f12, v0.t
    \\57dc409c vfrsub.vf v24, v4, f1, v0.t
    \\571448c2 vfwadd.vv v8, v4, v16
    \\575446c0 vfwadd.vf v8, v4, f12, v0.t
    \\571c48c8 vfwsub.vv v24, v4, v16, v0.t
    \\571440c8 vfwsub.vv v8, v4, v0, v0.t
    \\57d44aca vfwsub.vf v8, v4, f21
    \\571440d0 vfwadd.wv v8, v4, v0, v0.t
    \\57dc40d0 vfwadd.wf v24, v4, f1, v0.t
    \\571448da vfwsub.wv v8, v4, v16
    \\575446d8 vfwsub.wf v8, v4, f12, v0.t
    \\571c48e0 vfwmul.vv v24, v4, v16, v0.t
    \\57d44ae2 vfwmul.vf v8, v4, f21
    \\571440a0 vfmadd.vv v8, v0, v4, v0.t
    \\57dc40a0 vfmadd.vf v24, f1, v4, v0.t
    \\571448a6 vfnmadd.vv v8, v16, v4
    \\571440a4 vfnmadd.vv v8, v0, v4, v0.t
    \\575446a4 vfnmadd.vf v8, f12, v4, v0.t
    \\571c48a8 vfmsub.vv v24, v16, v4, v0.t
    \\57d44aaa vfmsub.vf v8, f21, v4
    \\571440ac vfnmsub.vv v8, v0, v4, v0.t
    \\57dc40ac vfnmsub.vf v24, f1, v4, v0.t
    \\575446ac vfnmsub.vf v8, f12, v4, v0.t
    \\571448b2 vfmacc.vv v8, v16, v4
    \\575446b0 vfmacc.vf v8, f12, v4, v0.t
    \\571c48b4 vfnmacc.vv v24, v16, v4, v0.t
    \\57d44ab6 vfnmacc.vf v8, f21, v4
    \\571440b8 vfmsac.vv v8, v0, v4, v0.t
    \\57dc40b8 vfmsac.vf v24, f1, v4, v0.t
    \\571448be vfnmsac.vv v8, v16, v4
    \\575446bc vfnmsac.vf v8, f12, v4, v0.t
    \\571c48ec vfwmaccbf16.vv v24, v16, v4, v0.t
    \\57d44aee vfwmaccbf16.vf v8, f21, v4
    \\575446ec vfwmaccbf16.vf v8, f12, v4, v0.t
    \\571440f0 vfwmacc.vv v8, v0, v4, v0.t
    \\57dc40f0 vfwmacc.vf v24, f1, v4, v0.t
    \\571448f6 vfwnmacc.vv v8, v16, v4
    \\575446f4 vfwnmacc.vf v8, f12, v4, v0.t
    \\571c48f8 vfwmsac.vv v24, v16, v4, v0.t
    \\571440f8 vfwmsac.vv v8, v0, v4, v0.t
    \\57d44afa vfwmsac.vf v8, f21, v4
    \\571440fc vfwnmsac.vv v8, v0, v4, v0.t
    \\57dc40fc vfwnmsac.vf v24, f1, v4, v0.t
    \\57144806 vfredusum.vs v8, v4, v16
    \\57144004 vfredsum.vs v8, v4, v0, v0.t
    \\571c480c vfredosum.vs v24, v4, v16, v0.t
    \\57144816 vfredmin.vs v8, v4, v16
    \\5714401c vfredmax.vs v8, v4, v0, v0.t
    \\571c48c4 vfwredusum.vs v24, v4, v16, v0.t
    \\571448c6 vfwredsum.vs v8, v4, v16
    \\571440c4 vfwredsum.vs v8, v4, v0, v0.t
    \\571440cc vfwredosum.vs v8, v4, v0, v0.t
    \\57dc405c vfmerge.vfm v24, v4, f1, v0
    \\57d40a5e vfmv.v.f v8, f21
    \\d7134042 vfmv.f.s f7, v4
    \\57dc0042 vfmv.s.f v24, f1
    \\5714404a vfcvt.xu.f.v v8, v4
    \\57944048 vfcvt.x.f.v v8, v4, v0.t
    \\571c4148 vfcvt.f.xu.v v24, v4, v0.t
    \\5794414a vfcvt.f.x.v v8, v4
    \\57144348 vfcvt.rtz.xu.f.v v8, v4, v0.t
    \\579c4348 vfcvt.rtz.x.f.v v24, v4, v0.t
    \\5714444a vfwcvt.xu.f.v v8, v4
    \\57944448 vfwcvt.x.f.v v8, v4, v0.t
    \\571c4548 vfwcvt.f.xu.v v24, v4, v0.t
    \\5794454a vfwcvt.f.x.v v8, v4
    \\57944548 vfwcvt.f.x.v v8, v4, v0.t
    \\57144648 vfwcvt.f.f.v v8, v4, v0.t
    \\579c4648 vfwcvtbf16.f.f.v v24, v4, v0.t
    \\5714474a vfwcvt.rtz.xu.f.v v8, v4
    \\57944748 vfwcvt.rtz.x.f.v v8, v4, v0.t
    \\571c4848 vfncvt.xu.f.w v24, v4, v0.t
    \\57144848 vfncvt.xu.f.w v8, v4, v0.t
    \\5794484a vfncvt.x.f.w v8, v4
    \\57144948 vfncvt.f.xu.w v8, v4, v0.t
    \\579c4948 vfncvt.f.x.w v24, v4, v0.t
    \\57144a4a vfncvt.f.f.w v8, v4
    \\57944a48 vfncvt.rod.f.f.w v8, v4, v0.t
    \\571c4b48 vfncvt.rtz.xu.f.w v24, v4, v0.t
    \\57944b4a vfncvt.rtz.x.f.w v8, v4
    \\57944e48 vfncvtbf16.f.f.w v8, v4, v0.t
    \\571c404c vfsqrt.v v24, v4, v0.t
    \\5714424e vfrsqrt7.v v8, v4
    \\5714424c vfrsqrt7.v v8, v4, v0.t
    \\5794424c vfrec7.v v8, v4, v0.t
    \\571c484c vfclass.v v24, v4, v0.t
    \\07840a02 vle8.v v8, (s5)
    \\07040601 vle8ff.v v8, (a2), v0.t
    \\078c9008 vlse8.v v24, (ra), s1, v0.t
    \\07042609 vlse8.v v8, (a2), s2, v0.t
    \\07844a06 vluxei8.v v8, (s5), v4
    \\0704460c vloxei8.v v8, (a2), v4, v0.t
    \\078c8002 vl1re8.v v24, (ra)
    \\07840a22 vlseg2e8.v v8, (s5)
    \\07040621 vlseg2e8ff.v v8, (a2), v0.t
    \\078c9028 vlsseg2e8.v v24, (ra), s1, v0.t
    \\07844a26 vluxseg2ei8.v v8, (s5), v4
    \\0704462c vloxseg2ei8.v v8, (a2), v4, v0.t
    \\078c8022 vl2re8.v v24, (ra)
    \\07840a42 vlseg3e8.v v8, (s5)
    \\07040640 vlseg3e8.v v8, (a2), v0.t
    \\07040641 vlseg3e8ff.v v8, (a2), v0.t
    \\078c9048 vlsseg3e8.v v24, (ra), s1, v0.t
    \\07844a46 vluxseg3ei8.v v8, (s5), v4
    \\0704464c vloxseg3ei8.v v8, (a2), v4, v0.t
    \\078c0060 vlseg4e8.v v24, (ra), v0.t
    \\07040660 vlseg4e8.v v8, (a2), v0.t
    \\07840a63 vlseg4e8ff.v v8, (s5)
    \\07042669 vlsseg4e8.v v8, (a2), s2, v0.t
    \\078c4064 vluxseg4ei8.v v24, (ra), v4, v0.t
    \\07844a6e vloxseg4ei8.v v8, (s5), v4
    \\07048662 vl4re8.v v8, (a2)
    \\078c0080 vlseg5e8.v v24, (ra), v0.t
    \\07840a83 vlseg5e8ff.v v8, (s5)
    \\07042689 vlsseg5e8.v v8, (a2), s2, v0.t
    \\078c4084 vluxseg5ei8.v v24, (ra), v4, v0.t
    \\07844a8e vloxseg5ei8.v v8, (s5), v4
    \\0704468c vloxseg5ei8.v v8, (a2), v4, v0.t
    \\070406a0 vlseg6e8.v v8, (a2), v0.t
    \\078c00a1 vlseg6e8ff.v v24, (ra), v0.t
    \\0784faab vlsseg6e8.v v8, (s5), t6
    \\070446a4 vluxseg6ei8.v v8, (a2), v4, v0.t
    \\078c40ac vloxseg6ei8.v v24, (ra), v4, v0.t
    \\070446ac vloxseg6ei8.v v8, (a2), v4, v0.t
    \\07840ac2 vlseg7e8.v v8, (s5)
    \\070406c1 vlseg7e8ff.v v8, (a2), v0.t
    \\078c90c8 vlsseg7e8.v v24, (ra), s1, v0.t
    \\07844ac6 vluxseg7ei8.v v8, (s5), v4
    \\070446cc vloxseg7ei8.v v8, (a2), v4, v0.t
    \\078c00e0 vlseg8e8.v v24, (ra), v0.t
    \\07840ae3 vlseg8e8ff.v v8, (s5)
    \\070426e9 vlsseg8e8.v v8, (a2), s2, v0.t
    \\078c40e4 vluxseg8ei8.v v24, (ra), v4, v0.t
    \\07844aee vloxseg8ei8.v v8, (s5), v4
    \\070446ec vloxseg8ei8.v v8, (a2), v4, v0.t
    \\070486e2 vl8re8.v v8, (a2)
    \\278c0000 vse8.v v24, (ra), v0.t
    \\2784fa0b vsse8.v v8, (s5), t6
    \\27044604 vsuxei8.v v8, (a2), v4, v0.t
    \\278c400c vsoxei8.v v24, (ra), v4, v0.t
    \\2704460c vsoxei8.v v8, (a2), v4, v0.t
    \\27840a22 vsseg2e8.v v8, (s5)
    \\27042629 vssseg2e8.v v8, (a2), s2, v0.t
    \\278c4024 vsuxseg2ei8.v v24, (ra), v4, v0.t
    \\27844a2e vsoxseg2ei8.v v8, (s5), v4
    \\27040640 vsseg3e8.v v8, (a2), v0.t
    \\278c9048 vssseg3e8.v v24, (ra), s1, v0.t
    \\27844a46 vsuxseg3ei8.v v8, (s5), v4
    \\2704464c vsoxseg3ei8.v v8, (a2), v4, v0.t
    \\278c0060 vsseg4e8.v v24, (ra), v0.t
    \\2784fa6b vssseg4e8.v v8, (s5), t6
    \\27042669 vssseg4e8.v v8, (a2), s2, v0.t
    \\27044664 vsuxseg4ei8.v v8, (a2), v4, v0.t
    \\278c406c vsoxseg4ei8.v v24, (ra), v4, v0.t
    \\27840a82 vsseg5e8.v v8, (s5)
    \\27042689 vssseg5e8.v v8, (a2), s2, v0.t
    \\278c4084 vsuxseg5ei8.v v24, (ra), v4, v0.t
    \\27044684 vsuxseg5ei8.v v8, (a2), v4, v0.t
    \\27844a8e vsoxseg5ei8.v v8, (s5), v4
    \\270406a0 vsseg6e8.v v8, (a2), v0.t
    \\278c90a8 vssseg6e8.v v24, (ra), s1, v0.t
    \\27844aa6 vsuxseg6ei8.v v8, (s5), v4
    \\270446ac vsoxseg6ei8.v v8, (a2), v4, v0.t
    \\278c00c0 vsseg7e8.v v24, (ra), v0.t
    \\2784facb vssseg7e8.v v8, (s5), t6
    \\270446c4 vsuxseg7ei8.v v8, (a2), v4, v0.t
    \\278c40cc vsoxseg7ei8.v v24, (ra), v4, v0.t
    \\27840ae2 vsseg8e8.v v8, (s5)
    \\270406e0 vsseg8e8.v v8, (a2), v0.t
    \\270426e9 vssseg8e8.v v8, (a2), s2, v0.t
    \\278c40e4 vsuxseg8ei8.v v24, (ra), v4, v0.t
    \\27844aee vsoxseg8ei8.v v8, (s5), v4
    \\07540600 vle16.v v8, (a2), v0.t
    \\07dc0001 vle16ff.v v24, (ra), v0.t
    \\07540601 vle16ff.v v8, (a2), v0.t
    \\07d4fa0b vlse16.v v8, (s5), t6
    \\07544604 vluxei16.v v8, (a2), v4, v0.t
    \\07dc400c vloxei16.v v24, (ra), v4, v0.t
    \\07d48a02 vl1re16.v v8, (s5)
    \\07540620 vlseg2e16.v v8, (a2), v0.t
    \\07dc0021 vlseg2e16ff.v v24, (ra), v0.t
    \\07d4fa2b vlsseg2e16.v v8, (s5), t6
    \\07544624 vluxseg2ei16.v v8, (a2), v4, v0.t
    \\07dc402c vloxseg2ei16.v v24, (ra), v4, v0.t
    \\07d48a22 vl2re16.v v8, (s5)
    \\07540640 vlseg3e16.v v8, (a2), v0.t
    \\07dc0041 vlseg3e16ff.v v24, (ra), v0.t
    \\07d4fa4b vlsseg3e16.v v8, (s5), t6
    \\07544644 vluxseg3ei16.v v8, (a2), v4, v0.t
    \\07dc404c vloxseg3ei16.v v24, (ra), v4, v0.t
    \\0754464c vloxseg3ei16.v v8, (a2), v4, v0.t
    \\07d40a62 vlseg4e16.v v8, (s5)
    \\07540661 vlseg4e16ff.v v8, (a2), v0.t
    \\07dc9068 vlsseg4e16.v v24, (ra), s1, v0.t
    \\07d44a66 vluxseg4ei16.v v8, (s5), v4
    \\0754466c vloxseg4ei16.v v8, (a2), v4, v0.t
    \\07dc8062 vl4re16.v v24, (ra)
    \\07d40a82 vlseg5e16.v v8, (s5)
    \\07540681 vlseg5e16ff.v v8, (a2), v0.t
    \\07dc9088 vlsseg5e16.v v24, (ra), s1, v0.t
    \\07d44a86 vluxseg5ei16.v v8, (s5), v4
    \\07544684 vluxseg5ei16.v v8, (a2), v4, v0.t
    \\0754468c vloxseg5ei16.v v8, (a2), v4, v0.t
    \\07dc00a0 vlseg6e16.v v24, (ra), v0.t
    \\07d40aa3 vlseg6e16ff.v v8, (s5)
    \\075426a9 vlsseg6e16.v v8, (a2), s2, v0.t
    \\07dc40a4 vluxseg6ei16.v v24, (ra), v4, v0.t
    \\075446a4 vluxseg6ei16.v v8, (a2), v4, v0.t
    \\07d44aae vloxseg6ei16.v v8, (s5), v4
    \\075406c0 vlseg7e16.v v8, (a2), v0.t
    \\07dc00c1 vlseg7e16ff.v v24, (ra), v0.t
    \\07d4facb vlsseg7e16.v v8, (s5), t6
    \\075446c4 vluxseg7ei16.v v8, (a2), v4, v0.t
    \\07dc40cc vloxseg7ei16.v v24, (ra), v4, v0.t
    \\07d40ae2 vlseg8e16.v v8, (s5)
    \\075406e1 vlseg8e16ff.v v8, (a2), v0.t
    \\07dc90e8 vlsseg8e16.v v24, (ra), s1, v0.t
    \\07d44ae6 vluxseg8ei16.v v8, (s5), v4
    \\075446e4 vluxseg8ei16.v v8, (a2), v4, v0.t
    \\075446ec vloxseg8ei16.v v8, (a2), v4, v0.t
    \\07dc80e2 vl8re16.v v24, (ra)
    \\27d40a02 vse16.v v8, (s5)
    \\27542609 vsse16.v v8, (a2), s2, v0.t
    \\27dc4004 vsuxei16.v v24, (ra), v4, v0.t
    \\27544604 vsuxei16.v v8, (a2), v4, v0.t
    \\27d44a0e vsoxei16.v v8, (s5), v4
    \\27540620 vsseg2e16.v v8, (a2), v0.t
    \\27dc9028 vssseg2e16.v v24, (ra), s1, v0.t
    \\27d44a26 vsuxseg2ei16.v v8, (s5), v4
    \\2754462c vsoxseg2ei16.v v8, (a2), v4, v0.t
    \\27dc0040 vsseg3e16.v v24, (ra), v0.t
    \\27d4fa4b vssseg3e16.v v8, (s5), t6
    \\27544644 vsuxseg3ei16.v v8, (a2), v4, v0.t
    \\27dc404c vsoxseg3ei16.v v24, (ra), v4, v0.t
    \\27d40a62 vsseg4e16.v v8, (s5)
    \\27540660 vsseg4e16.v v8, (a2), v0.t
    \\27542669 vssseg4e16.v v8, (a2), s2, v0.t
    \\27dc4064 vsuxseg4ei16.v v24, (ra), v4, v0.t
    \\27d44a6e vsoxseg4ei16.v v8, (s5), v4
    \\27540680 vsseg5e16.v v8, (a2), v0.t
    \\27dc9088 vssseg5e16.v v24, (ra), s1, v0.t
    \\27542689 vssseg5e16.v v8, (a2), s2, v0.t
    \\27d44a86 vsuxseg5ei16.v v8, (s5), v4
    \\2754468c vsoxseg5ei16.v v8, (a2), v4, v0.t
    \\27dc00a0 vsseg6e16.v v24, (ra), v0.t
    \\27d4faab vssseg6e16.v v8, (s5), t6
    \\275446a4 vsuxseg6ei16.v v8, (a2), v4, v0.t
    \\27dc40ac vsoxseg6ei16.v v24, (ra), v4, v0.t
    \\27d40ac2 vsseg7e16.v v8, (s5)
    \\275426c9 vssseg7e16.v v8, (a2), s2, v0.t
    \\27dc40c4 vsuxseg7ei16.v v24, (ra), v4, v0.t
    \\27d44ace vsoxseg7ei16.v v8, (s5), v4
    \\275446cc vsoxseg7ei16.v v8, (a2), v4, v0.t
    \\275406e0 vsseg8e16.v v8, (a2), v0.t
    \\27dc90e8 vssseg8e16.v v24, (ra), s1, v0.t
    \\27d44ae6 vsuxseg8ei16.v v8, (s5), v4
    \\275446ec vsoxseg8ei16.v v8, (a2), v4, v0.t
    \\07ec0000 vle32.v v24, (ra), v0.t
    \\07640600 vle32.v v8, (a2), v0.t
    \\07e40a03 vle32ff.v v8, (s5)
    \\07642609 vlse32.v v8, (a2), s2, v0.t
    \\07ec4004 vluxei32.v v24, (ra), v4, v0.t
    \\07e44a0e vloxei32.v v8, (s5), v4
    \\07648602 vl1re32.v v8, (a2)
    \\07ec0020 vlseg2e32.v v24, (ra), v0.t
    \\07e40a23 vlseg2e32ff.v v8, (s5)
    \\07642629 vlsseg2e32.v v8, (a2), s2, v0.t
    \\07ec4024 vluxseg2ei32.v v24, (ra), v4, v0.t
    \\07e44a2e vloxseg2ei32.v v8, (s5), v4
    \\0764462c vloxseg2ei32.v v8, (a2), v4, v0.t
    \\07648622 vl2re32.v v8, (a2)
    \\07ec0040 vlseg3e32.v v24, (ra), v0.t
    \\07e40a43 vlseg3e32ff.v v8, (s5)
    \\07642649 vlsseg3e32.v v8, (a2), s2, v0.t
    \\07ec4044 vluxseg3ei32.v v24, (ra), v4, v0.t
    \\07644644 vluxseg3ei32.v v8, (a2), v4, v0.t
    \\07e44a4e vloxseg3ei32.v v8, (s5), v4
    \\07640660 vlseg4e32.v v8, (a2), v0.t
    \\07ec0061 vlseg4e32ff.v v24, (ra), v0.t
    \\07e4fa6b vlsseg4e32.v v8, (s5), t6
    \\07644664 vluxseg4ei32.v v8, (a2), v4, v0.t
    \\07ec406c vloxseg4ei32.v v24, (ra), v4, v0.t
    \\07e48a62 vl4re32.v v8, (s5)
    \\07640680 vlseg5e32.v v8, (a2), v0.t
    \\07ec0081 vlseg5e32ff.v v24, (ra), v0.t
    \\07e4fa8b vlsseg5e32.v v8, (s5), t6
    \\07642689 vlsseg5e32.v v8, (a2), s2, v0.t
    \\07644684 vluxseg5ei32.v v8, (a2), v4, v0.t
    \\07ec408c vloxseg5ei32.v v24, (ra), v4, v0.t
    \\07e40aa2 vlseg6e32.v v8, (s5)
    \\076406a1 vlseg6e32ff.v v8, (a2), v0.t
    \\07ec90a8 vlsseg6e32.v v24, (ra), s1, v0.t
    \\076426a9 vlsseg6e32.v v8, (a2), s2, v0.t
    \\07e44aa6 vluxseg6ei32.v v8, (s5), v4
    \\076446ac vloxseg6ei32.v v8, (a2), v4, v0.t
    \\07ec00c0 vlseg7e32.v v24, (ra), v0.t
    \\07e40ac3 vlseg7e32ff.v v8, (s5)
    \\076426c9 vlsseg7e32.v v8, (a2), s2, v0.t
    \\07ec40c4 vluxseg7ei32.v v24, (ra), v4, v0.t
    \\07e44ace vloxseg7ei32.v v8, (s5), v4
    \\076406e0 vlseg8e32.v v8, (a2), v0.t
    \\07ec00e1 vlseg8e32ff.v v24, (ra), v0.t
    \\07e4faeb vlsseg8e32.v v8, (s5), t6
    \\076426e9 vlsseg8e32.v v8, (a2), s2, v0.t
    \\076446e4 vluxseg8ei32.v v8, (a2), v4, v0.t
    \\07ec40ec vloxseg8ei32.v v24, (ra), v4, v0.t
    \\07e48ae2 vl8re32.v v8, (s5)
    \\27640600 vse32.v v8, (a2), v0.t
    \\27ec9008 vsse32.v v24, (ra), s1, v0.t
    \\27642609 vsse32.v v8, (a2), s2, v0.t
    \\27e44a06 vsuxei32.v v8, (s5), v4
    \\2764460c vsoxei32.v v8, (a2), v4, v0.t
    \\27ec0020 vsseg2e32.v v24, (ra), v0.t
    \\27e4fa2b vssseg2e32.v v8, (s5), t6
    \\27644624 vsuxseg2ei32.v v8, (a2), v4, v0.t
    \\27ec402c vsoxseg2ei32.v v24, (ra), v4, v0.t
    \\27e40a42 vsseg3e32.v v8, (s5)
    \\27642649 vssseg3e32.v v8, (a2), s2, v0.t
    \\27ec4044 vsuxseg3ei32.v v24, (ra), v4, v0.t
    \\27e44a4e vsoxseg3ei32.v v8, (s5), v4
    \\2764464c vsoxseg3ei32.v v8, (a2), v4, v0.t
    \\27640660 vsseg4e32.v v8, (a2), v0.t
    \\27ec9068 vssseg4e32.v v24, (ra), s1, v0.t
    \\27e44a66 vsuxseg4ei32.v v8, (s5), v4
    \\2764466c vsoxseg4ei32.v v8, (a2), v4, v0.t
    \\27ec0080 vsseg5e32.v v24, (ra), v0.t
    \\27640680 vsseg5e32.v v8, (a2), v0.t
    \\27e4fa8b vssseg5e32.v v8, (s5), t6
    \\27644684 vsuxseg5ei32.v v8, (a2), v4, v0.t
    \\27ec408c vsoxseg5ei32.v v24, (ra), v4, v0.t
    \\27e40aa2 vsseg6e32.v v8, (s5)
    \\276426a9 vssseg6e32.v v8, (a2), s2, v0.t
    \\27ec40a4 vsuxseg6ei32.v v24, (ra), v4, v0.t
    \\27e44aae vsoxseg6ei32.v v8, (s5), v4
    \\276406c0 vsseg7e32.v v8, (a2), v0.t
    \\27ec90c8 vssseg7e32.v v24, (ra), s1, v0.t
    \\27e44ac6 vsuxseg7ei32.v v8, (s5), v4
    \\276446c4 vsuxseg7ei32.v v8, (a2), v4, v0.t
    \\276446cc vsoxseg7ei32.v v8, (a2), v4, v0.t
    \\27ec00e0 vsseg8e32.v v24, (ra), v0.t
    \\27e4faeb vssseg8e32.v v8, (s5), t6
    \\276446e4 vsuxseg8ei32.v v8, (a2), v4, v0.t
    \\27ec40ec vsoxseg8ei32.v v24, (ra), v4, v0.t
    \\276446ec vsoxseg8ei32.v v8, (a2), v4, v0.t
    \\07f40a02 vle64.v v8, (s5)
    \\07740601 vle64ff.v v8, (a2), v0.t
    \\07fc9008 vlse64.v v24, (ra), s1, v0.t
    \\07f44a06 vluxei64.v v8, (s5), v4
    \\0774460c vloxei64.v v8, (a2), v4, v0.t
    \\07fc8002 vl1re64.v v24, (ra)
    \\07f40a22 vlseg2e64.v v8, (s5)
    \\07740621 vlseg2e64ff.v v8, (a2), v0.t
    \\07fc9028 vlsseg2e64.v v24, (ra), s1, v0.t
    \\07f44a26 vluxseg2ei64.v v8, (s5), v4
    \\07744624 vluxseg2ei64.v v8, (a2), v4, v0.t
    \\0774462c vloxseg2ei64.v v8, (a2), v4, v0.t
    \\07fc8022 vl2re64.v v24, (ra)
    \\07f40a42 vlseg3e64.v v8, (s5)
    \\07740641 vlseg3e64ff.v v8, (a2), v0.t
    \\07fc9048 vlsseg3e64.v v24, (ra), s1, v0.t
    \\07742649 vlsseg3e64.v v8, (a2), s2, v0.t
    \\07f44a46 vluxseg3ei64.v v8, (s5), v4
    \\0774464c vloxseg3ei64.v v8, (a2), v4, v0.t
    \\07fc0060 vlseg4e64.v v24, (ra), v0.t
    \\07f40a63 vlseg4e64ff.v v8, (s5)
    \\07742669 vlsseg4e64.v v8, (a2), s2, v0.t
    \\07fc4064 vluxseg4ei64.v v24, (ra), v4, v0.t
    \\07f44a6e vloxseg4ei64.v v8, (s5), v4
    \\07748662 vl4re64.v v8, (a2)
    \\07fc0080 vlseg5e64.v v24, (ra), v0.t
    \\07f40a83 vlseg5e64ff.v v8, (s5)
    \\07740681 vlseg5e64ff.v v8, (a2), v0.t
    \\07742689 vlsseg5e64.v v8, (a2), s2, v0.t
    \\07fc4084 vluxseg5ei64.v v24, (ra), v4, v0.t
    \\07f44a8e vloxseg5ei64.v v8, (s5), v4
    \\077406a0 vlseg6e64.v v8, (a2), v0.t
    \\07fc00a1 vlseg6e64ff.v v24, (ra), v0.t
    \\077406a1 vlseg6e64ff.v v8, (a2), v0.t
    \\07f4faab vlsseg6e64.v v8, (s5), t6
    \\077446a4 vluxseg6ei64.v v8, (a2), v4, v0.t
    \\07fc40ac vloxseg6ei64.v v24, (ra), v4, v0.t
    \\07f40ac2 vlseg7e64.v v8, (s5)
    \\077406c1 vlseg7e64ff.v v8, (a2), v0.t
    \\07fc90c8 vlsseg7e64.v v24, (ra), s1, v0.t
    \\07f44ac6 vluxseg7ei64.v v8, (s5), v4
    \\077446cc vloxseg7ei64.v v8, (a2), v4, v0.t
    \\07fc00e0 vlseg8e64.v v24, (ra), v0.t
    \\07f40ae3 vlseg8e64ff.v v8, (s5)
    \\077406e1 vlseg8e64ff.v v8, (a2), v0.t
    \\077426e9 vlsseg8e64.v v8, (a2), s2, v0.t
    \\07fc40e4 vluxseg8ei64.v v24, (ra), v4, v0.t
    \\07f44aee vloxseg8ei64.v v8, (s5), v4
    \\077486e2 vl8re64.v v8, (a2)
    \\27fc0000 vse64.v v24, (ra), v0.t
    \\27740600 vse64.v v8, (a2), v0.t
    \\27f4fa0b vsse64.v v8, (s5), t6
    \\27744604 vsuxei64.v v8, (a2), v4, v0.t
    \\27fc400c vsoxei64.v v24, (ra), v4, v0.t
    \\27f40a22 vsseg2e64.v v8, (s5)
    \\27742629 vssseg2e64.v v8, (a2), s2, v0.t
    \\27fc4024 vsuxseg2ei64.v v24, (ra), v4, v0.t
    \\27f44a2e vsoxseg2ei64.v v8, (s5), v4
    \\27740640 vsseg3e64.v v8, (a2), v0.t
    \\27fc9048 vssseg3e64.v v24, (ra), s1, v0.t
    \\27f44a46 vsuxseg3ei64.v v8, (s5), v4
    \\27744644 vsuxseg3ei64.v v8, (a2), v4, v0.t
    \\2774464c vsoxseg3ei64.v v8, (a2), v4, v0.t
    \\27fc0060 vsseg4e64.v v24, (ra), v0.t
    \\27f4fa6b vssseg4e64.v v8, (s5), t6
    \\27744664 vsuxseg4ei64.v v8, (a2), v4, v0.t
    \\27fc406c vsoxseg4ei64.v v24, (ra), v4, v0.t
    \\2774466c vsoxseg4ei64.v v8, (a2), v4, v0.t
    \\27f40a82 vsseg5e64.v v8, (s5)
    \\27742689 vssseg5e64.v v8, (a2), s2, v0.t
    \\27fc4084 vsuxseg5ei64.v v24, (ra), v4, v0.t
    \\27f44a8e vsoxseg5ei64.v v8, (s5), v4
    \\277406a0 vsseg6e64.v v8, (a2), v0.t
    \\27fc90a8 vssseg6e64.v v24, (ra), s1, v0.t
    \\27f44aa6 vsuxseg6ei64.v v8, (s5), v4
    \\277446ac vsoxseg6ei64.v v8, (a2), v4, v0.t
    \\27fc00c0 vsseg7e64.v v24, (ra), v0.t
    \\27f4facb vssseg7e64.v v8, (s5), t6
    \\277426c9 vssseg7e64.v v8, (a2), s2, v0.t
    \\277446c4 vsuxseg7ei64.v v8, (a2), v4, v0.t
    \\27fc40cc vsoxseg7ei64.v v24, (ra), v4, v0.t
    \\27f40ae2 vsseg8e64.v v8, (s5)
    \\277426e9 vssseg8e64.v v8, (a2), s2, v0.t
    \\27fc40e4 vsuxseg8ei64.v v24, (ra), v4, v0.t
    \\277446e4 vsuxseg8ei64.v v8, (a2), v4, v0.t
    \\27f44aee vsoxseg8ei64.v v8, (s5), v4
    \\27048602 vs1r.v v8, (a2)
    \\078c8002 vl1r.v v24, (ra)
    \\27848a22 vs2r.v v8, (s5)
    \\07048622 vl2r.v v8, (a2)
    \\278c8062 vs4r.v v24, (ra)
    \\07848a62 vl4r.v v8, (s5)
    \\270486e2 vs8r.v v8, (a2)
    \\078c80e2 vl8r.v v24, (ra)
    \\0784ba02 vlm.v v8, (s5)
    \\2704b602 vsm.v v8, (a2)
    \\078cb002 vle1.v v24, (ra)
    \\2784ba02 vse1.v v8, (s5)
    \\d773f601 vsetvli t2, a2, e64, mf2, tu, mu
    \\d7ff38c5 vsetivli t6, 17, e32, m8, ta, mu
    \\57f5fa81 vsetvl a0, s5, t6
    \\5744400c vneg.v v8, v4, v0.t
    \\57bc4f2c vnot.v v24, v4, v0.t
    \\576440c6 vwcvt.x.x.v v8, v4
    \\576440c0 vwcvtu.x.x.v v8, v4, v0.t
    \\574c40b0 vncvt.x.x.w v24, v4, v0.t
    \\5704486a vmsgtu.vv v8, v16, v4
    \\5704406c vmsgt.vv v8, v0, v4, v0.t
    \\570c4870 vmsgeu.vv v24, v16, v4, v0.t
    \\57044876 vmsge.vv v8, v16, v4
    \\57044074 vmsge.vv v8, v0, v4, v0.t
    \\5714406c vmfgt.vv v8, v0, v4, v0.t
    \\571c4864 vmfge.vv v24, v16, v4, v0.t
    \\57140827 vfneg.v v8, v16
    \\57140829 vfabs.v v8, v16, v0.t
    \\572c0867 vmmv.m v24, v16
    \\57240877 vmnot.m v8, v16
    \\572c8c6f vmclr.m v24
    \\5724847e vmset.m v8
    \\572440a0 vqdotu.vv v8, v4, v0, v0.t
    \\57ec40a0 vqdotu.vx v24, v4, ra, v0.t
    \\572448b2 vqdot.vv v8, v4, v16
    \\576446b0 vqdot.vx v8, v4, a2, v0.t
    \\572c48a8 vqdotsu.vv v24, v4, v16, v0.t
    \\572440a8 vqdotsu.vv v8, v4, v0, v0.t
    \\57e44aaa vqdotsu.vx v8, v4, s5
    \\576446b8 vqdotus.vx v8, v4, a2, v0.t
    \\772c40a2 vaesdm.vv v24, v4
    \\772440a6 vaesdm.vs v8, v4
    \\77a440a2 vaesdf.vv v8, v4
    \\77ac40a6 vaesdf.vs v24, v4
    \\772441a2 vaesem.vv v8, v4
    \\772441a6 vaesem.vs v8, v4
    \\77ac41a2 vaesef.vv v24, v4
    \\77a441a6 vaesef.vs v8, v4
    \\772448a2 vsm4r.vv v8, v4
    \\772c48a6 vsm4r.vs v24, v4
    \\77a443a6 vaesz.vs v8, v4
    \\77a448a2 vgmul.vv v8, v4
    \\77ac488a vaeskf1.vi v24, v4, 17
    \\772440aa vaeskf2.vi v8, v4, 0
    \\77a44f86 vsm4k.vi v8, v4, 31
    \\77ac48ae vsm3c.vi v24, v4, 17
    \\772448b6 vsha2ms.vv v8, v4, v16
    \\772440ba vsha2ch.vv v8, v4, v0
    \\772c48be vsha2cl.vv v24, v4, v16
    \\77244882 vsm3me.vv v8, v4, v16
    \\772440b2 vghsh.vv v8, v4, v0
    \\772c488e vghsh.vs v24, v4, v16
    \\77a448a6 vgmul.vs v8, v4
    \\d7720501 vsetvli t0, a0, e32
    \\5770e008 vsetvli zero, zero, e16, mf4, tu, ma
    \\57f5350d vsetvli a0, a1, 211
    \\57344276 vmslt.vi v8, v4, 5
    \\57b44772 vmsltu.vi v8, v4, 16
    \\5734487c vmsge.vi v8, v4, -15, v0.t
    \\5734407a vmsgeu.vi v8, v4, 1
    \\538510f2 fli.d fa0, min
    \\530513f0 fli.s fa0, 0.0625
    \\53851ff4 fli.h fa0, nan
    \\73d02100 fsrmi 3
    \\73d52100 fsrmi a0, 3
    \\73d01400 fsflagsi 9
    \\732520c2 csrr a0, vlenb
    \\7325f033 csrr a0, mhpmevent31
    \\7350a100 csrw vxrm, 2
    \\2f25b628 amocas.w a0, a1, (a2)
    \\2f35b62e amocas.d.aqrl a0, a1, (a2)
    \\2f45c72c amocas.q.aq a0, a2, (a4)
    \\2f05b600 amoadd.b a0, a1, (a2)
    \\2f15b6e2 amomaxu.h.rl a0, a1, (a2)
    \\2f35b64c ssamoswap.d.aq a0, a1, (a2)
    \\33005000 ntl.all
    \\7300d000 wrs.nto
    \\17500000 lpad 5
    \\3385c500 .insn r 0x33, 0, 0, a0, a1, a2
    \\4385c568 .insn r4 0x43, 0, 0, a0, a1, a2, a3
    \\0bf525fe .insn r CUSTOM_0, 7, 0x7f, fa0, a1, x2
    \\1385d500 .insn i OP_IMM, 0, a0, a1, 13
    \\03350101 .insn i LOAD, 3, a0, 16(sp)
    \\2338a1fe .insn s STORE, 3, a0, -16(sp)
    \\37f5ffff .insn u LUI, a0, 0xfffff
    \\13000000 .insn 0x00000013
    \\13000000 .insn 4, 0x00000013
    \\0100 .insn 0x0001
    \\0100 c.nop
    \\0290 c.ebreak
    \\0115 c.addi a0, -32
    \\fd27 c.addiw a5, 31
    \\7d55 c.li a0, -1
    \\7d75 c.lui a0, 0xfffff
    \\7d64 c.lui s0, 31
    \\0171 c.addi16sp sp, -512
    \\7d61 c.addi16sp sp, 496
    \\e81f c.addi4spn a0, sp, 1020
    \\7e15 c.slli a0, 63
    \\0591 c.srli a0, 33
    \\8584 c.srai s1, 1
    \\ed9b c.andi a5, -5
    \\0d8d c.sub a0, a1
    \\258c c.xor s0, s1
    \\4d8d c.or a0, a1
    \\6d8d c.and a0, a1
    \\0d9d c.subw a0, a1
    \\2d9d c.addw a0, a1
    \\8280 c.jr ra
    \\829f c.jalr t6
    \\7e85 c.mv a0, t6
    \\aa9f c.add t6, a0
    \\e85d c.lw a0, 124(a1)
    \\a8c1 c.sw a0, 64(a1)
    \\e87d c.ld a0, 248(a1)
    \\28e4 c.sd a0, 72(s0)
    \\e825 c.fld fa0, 200(a1)
    \\80a5 c.fsd fs0, 8(a1)
    \\fe52 c.lwsp t0, 252(sp)
    \\fe70 c.ldsp ra, 504(sp)
    \\b220 c.fldsp ft1, 264(sp)
    \\82c3 c.swsp zero, 196(sp)
    \\86e4 c.sdsp ra, 72(sp)
    \\aaa6 c.fsdsp fa0, 328(sp)
    \\e881 c.lbu a0, 3(a1)
    \\a885 c.lhu a0, 2(a1)
    \\c885 c.lh a0, 0(a1)
    \\c889 c.sb a0, 1(a1)
    \\a88d c.sh a0, 2(a1)
    \\619d c.zext.b a0
    \\659d c.sext.b a0
    \\699c c.zext.h s0
    \\6d9d c.sext.h a0
    \\719d c.zext.w a0
    \\759d c.not a0
    \\4d9d c.mul a0, a1
    \\8841 c.lw a0, (a1)
    \\1395850313558543 sext.b a0, a1
    \\42b8 cm.push {ra}, -16
    \\5eb8 cm.push {ra, s0}, -64
    \\62b8 cm.push {ra, s0-s1}, -32
    \\feb8 cm.push {ra, s0-s11}, -160
    \\96ba cm.pop {ra, s0-s4}, 64
    \\eebe cm.popret {ra, s0-s9}, 144
    \\72bc cm.popretz {ra, s0-s2}, 32
    \\66ac cm.mva01s s0, s1
    \\aaaf cm.mvsa01 s7, s2
    \\7ea0 cm.jt 31
    \\fea3 cm.jalt 255
    \\5744456e57248476 vmsge.vx v8, v4, a0
    \\574445685724806e vmsgeu.vx v8, v4, a0, v0.t
    \\5741456e57200162 vmsge.vx v0, v4, a0, v0.t, v2
    \\5741456a57210162572480625724246a vmsgeu.vx v8, v4, a0, v0.t, v2
;

pub const rv32 =
    \\93df8069 rev8 t6, ra
    \\9313f608 zip t2, a2
    \\93dff008 unzip t6, ra
    \\b38f905c sha512sig0h t6, ra, s1
    \\3385fa55 sha512sig0l a0, s5, t6
    \\b303265f sha512sig1h t2, a2, s2
    \\b38f9056 sha512sig1l t6, ra, s1
    \\3385fa51 sha512sum0r a0, s5, t6
    \\b3032653 sha512sum1r t2, a2, s2
    \\b30326eb aes32dsi t2, a2, s2, 3
    \\b38f906e aes32dsmi t6, ra, s1, 1
    \\3385fa23 aes32esi a0, s5, t6, 0
    \\b30326e7 aes32esmi t2, a2, s2, 3
    \\d30316e2 fmvh.x.d t2, f12
    \\d38f90b2 fmvp.d.x f31, ra, s1
    \\f32f00c8 rdcycleh t6
    \\732510c8 rdtimeh a0
    \\f32320c8 rdinstreth t2
    \\e87d c.flw fa0, 124(a1)
    \\a8e1 c.fsw fa0, 64(a1)
    \\7e75 c.flwsp fa0, 252(sp)
    \\aae3 c.fswsp fa0, 196(sp)
    \\7e05 c.slli a0, 31
    \\732500c8 csrr a0, cycleh
    \\7325303a csrr a0, pmpcfg3
    \\2f35c728 amocas.d a0, a2, (a4)
    \\3385c5ea aes32dsi a0, a1, a2, 3
    \\1395050113550541 sext.h a0, a1
    \\feb8 cm.push {ra, s0-s11}, -112
;

pub const jumps =
    \\01a0 7: c.j 7b
    \\11c10100 c.beqz a0, 7f; c.nop; 7:
    \\0100fdfc 7: c.nop; c.bnez s1, 7b
    \\31a0000000000000000000000100 c.j 7f; .zero 10; 7: c.nop
    \\6302b500 .insn b BRANCH, 0, a0, a1, 7f; 7:
    \\ef000000 7: .insn j JAL, ra, 7b
    \\9702000067808200 jump 7f, t0; 7:
;
