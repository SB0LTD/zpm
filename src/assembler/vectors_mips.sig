//! Known encodings of MIPS for vectors_test.sig: nearly all that mips_table.sig has. Plain data; the bytes
//! were checked against another assembler.

pub const known =
    \\781cef0d sll.b $w28, $w29, $w28
    \\783e5b0d sll.h $w12, $w11, $w30
    \\785c32cd sll.w $w11, $w6, $w28
    \\78654ccd sll.d $w19, $w9, $w5
    \\789cc88d sra.b $w2, $w25, $w28
    \\78a4028d sra.h $w10, $w0, $w4
    \\78cc10cd sra.w $w3, $w2, $w12
    \\78fd0bcd sra.d $w15, $w1, $w29
    \\790ce50d srl.b $w20, $w28, $w12
    \\793f938d srl.h $w14, $w18, $w31
    \\795d280d srl.w $w0, $w5, $w29
    \\7965d44d srl.d $w17, $w26, $w5
    \\798ea40d bclr.b $w16, $w20, $w14
    \\79a40c8d bclr.h $w18, $w1, $w4
    \\79c6c98d bclr.w $w6, $w25, $w6
    \\79e4c48d bclr.d $w18, $w24, $w4
    \\7a0d004d bset.b $w1, $w0, $w13
    \\7a3e1b4d bset.h $w13, $w3, $w30
    \\7a5ace0d bset.w $w24, $w25, $w26
    \\7a71610d bset.d $w4, $w12, $w17
    \\7a932d4d bneg.b $w21, $w5, $w19
    \\7aba054d bneg.h $w21, $w0, $w26
    \\7acf41cd bneg.w $w7, $w8, $w15
    \\7ae3018d bneg.d $w6, $w0, $w3
    \\7b0bff4d binsl.b $w29, $w31, $w11
    \\7b2ce30d binsl.h $w12, $w28, $w12
    \\7b58d20d binsl.w $w8, $w26, $w24
    \\7b7ac9cd binsl.d $w7, $w25, $w26
    \\7b91034d binsr.b $w13, $w0, $w17
    \\7bad0ccd binsr.h $w19, $w1, $w13
    \\7bc6cacd binsr.w $w11, $w25, $w6
    \\7bed488d binsr.d $w2, $w9, $w13
    \\7800870e addv.b $w28, $w16, $w0
    \\7838954e addv.h $w21, $w18, $w24
    \\7845210e addv.w $w4, $w4, $w5
    \\78607b4e addv.d $w13, $w15, $w0
    \\789dbdce subv.b $w23, $w23, $w29
    \\78a8f20e subv.h $w8, $w30, $w8
    \\78c95e0e subv.w $w24, $w11, $w9
    \\78ef74ce subv.d $w19, $w14, $w15
    \\790c530e max_s.b $w12, $w10, $w12
    \\7925f60e max_s.h $w24, $w30, $w5
    \\79461e8e max_s.w $w26, $w3, $w6
    \\7970118e max_s.d $w6, $w2, $w16
    \\7990cbce max_u.b $w15, $w25, $w16
    \\79b2fe8e max_u.h $w26, $w31, $w18
    \\79c822ce max_u.w $w11, $w4, $w8
    \\79e4f38e max_u.d $w14, $w30, $w4
    \\7a0d6c4e min_s.b $w17, $w13, $w13
    \\7a31204e min_s.h $w1, $w4, $w17
    \\7a4fe68e min_s.w $w26, $w28, $w15
    \\7a6b10ce min_s.d $w3, $w2, $w11
    \\7a88bc8e min_u.b $w18, $w23, $w8
    \\7aa8b94e min_u.h $w5, $w23, $w8
    \\7ac8af0e min_u.w $w28, $w21, $w8
    \\7afe088e min_u.d $w2, $w1, $w30
    \\7b029d8e max_a.b $w22, $w19, $w2
    \\7b3e204e max_a.h $w1, $w4, $w30
    \\7b54990e max_a.w $w4, $w19, $w20
    \\7b64220e max_a.d $w8, $w4, $w4
    \\7b82bf0e min_a.b $w28, $w23, $w2
    \\7bb6aa0e min_a.h $w8, $w21, $w22
    \\7bc4f14e min_a.w $w5, $w30, $w4
    \\7bff0e8e min_a.d $w26, $w1, $w31
    \\7818c00f ceq.b $w0, $w24, $w24
    \\7825200f ceq.h $w0, $w4, $w5
    \\7850394f ceq.w $w5, $w7, $w16
    \\7878ae8f ceq.d $w26, $w21, $w24
    \\791de74f clt_s.b $w29, $w28, $w29
    \\7933094f clt_s.h $w5, $w1, $w19
    \\7941f14f clt_s.w $w5, $w30, $w1
    \\797f3b8f clt_s.d $w14, $w7, $w31
    \\798087cf clt_u.b $w31, $w16, $w0
    \\79a99dcf clt_u.h $w23, $w19, $w9
    \\79d5530f clt_u.w $w12, $w10, $w21
    \\79efff0f clt_u.d $w28, $w31, $w15
    \\7a10cd0f cle_s.b $w20, $w25, $w16
    \\7a2cdb0f cle_s.h $w12, $w27, $w12
    \\7a4ec34f cle_s.w $w13, $w24, $w14
    \\7a686d0f cle_s.d $w20, $w13, $w8
    \\7a96fa0f cle_u.b $w8, $w31, $w22
    \\7ab1208f cle_u.h $w2, $w4, $w17
    \\7adc3a8f cle_u.w $w10, $w7, $w28
    \\7aed8f8f cle_u.d $w30, $w17, $w13
    \\781fc690 add_a.b $w26, $w24, $w31
    \\7834e510 add_a.h $w20, $w28, $w20
    \\78511110 add_a.w $w4, $w2, $w17
    \\78768890 add_a.d $w2, $w17, $w22
    \\78880cd0 adds_a.b $w19, $w1, $w8
    \\78acee50 adds_a.h $w25, $w29, $w12
    \\78cf8850 adds_a.w $w1, $w17, $w15
    \\78e71a50 adds_a.d $w9, $w3, $w7
    \\79173710 adds_s.b $w28, $w6, $w23
    \\792c6110 adds_s.h $w4, $w12, $w12
    \\794b8790 adds_s.w $w30, $w16, $w11
    \\7962f010 adds_s.d $w0, $w30, $w2
    \\799172d0 adds_u.b $w11, $w14, $w17
    \\79b95590 adds_u.h $w22, $w10, $w25
    \\79da2b90 adds_u.w $w14, $w5, $w26
    \\79fc4610 adds_u.d $w24, $w8, $w28
    \\7a006750 ave_s.b $w29, $w12, $w0
    \\7a3dae10 ave_s.h $w24, $w21, $w29
    \\7a466d10 ave_s.w $w20, $w13, $w6
    \\7a6f69d0 ave_s.d $w7, $w13, $w15
    \\7a932e10 ave_u.b $w24, $w5, $w19
    \\7aa18510 ave_u.h $w20, $w16, $w1
    \\7ac22d90 ave_u.w $w22, $w5, $w2
    \\7afaaf10 ave_u.d $w28, $w21, $w26
    \\7b01fc50 aver_s.b $w17, $w31, $w1
    \\7b3b2350 aver_s.h $w13, $w4, $w27
    \\7b555890 aver_s.w $w2, $w11, $w21
    \\7b69f210 aver_s.d $w8, $w30, $w9
    \\7b85ff10 aver_u.b $w28, $w31, $w5
    \\7bb2e390 aver_u.h $w14, $w28, $w18
    \\7bd38290 aver_u.w $w10, $w16, $w19
    \\7bf36e10 aver_u.d $w24, $w13, $w19
    \\781f8a51 subs_s.b $w9, $w17, $w31
    \\7827d311 subs_s.h $w12, $w26, $w7
    \\7841c011 subs_s.w $w0, $w24, $w1
    \\7867c891 subs_s.d $w2, $w25, $w7
    \\788a2fd1 subs_u.b $w31, $w5, $w10
    \\78bae911 subs_u.h $w4, $w29, $w26
    \\78cf8e51 subs_u.w $w25, $w17, $w15
    \\78e8ff91 subs_u.d $w30, $w31, $w8
    \\791edd51 subsus_u.b $w21, $w27, $w30
    \\792c3511 subsus_u.h $w20, $w6, $w12
    \\79500e91 subsus_u.w $w26, $w1, $w16
    \\79620a11 subsus_u.d $w8, $w1, $w2
    \\798e4b11 subsuu_s.b $w12, $w9, $w14
    \\79b49011 subsuu_s.h $w0, $w18, $w20
    \\79df7d91 subsuu_s.w $w22, $w15, $w31
    \\79e7f991 subsuu_s.d $w6, $w31, $w7
    \\7a1b6411 asub_s.b $w16, $w12, $w27
    \\7a3ac051 asub_s.h $w1, $w24, $w26
    \\7a4d6a91 asub_s.w $w10, $w13, $w13
    \\7a6e4351 asub_s.d $w13, $w8, $w14
    \\7a945d91 asub_u.b $w22, $w11, $w20
    \\7aad6511 asub_u.h $w20, $w12, $w13
    \\7ac83311 asub_u.w $w12, $w6, $w8
    \\7ae543d1 asub_u.d $w15, $w8, $w5
    \\7806c412 mulv.b $w16, $w24, $w6
    \\7828d6d2 mulv.h $w27, $w26, $w8
    \\7841cb12 mulv.w $w12, $w25, $w1
    \\78766192 mulv.d $w6, $w12, $w22
    \\78953dd2 maddv.b $w23, $w7, $w21
    \\78be2312 maddv.h $w12, $w4, $w30
    \\78c20992 maddv.w $w6, $w1, $w2
    \\78ec4f92 maddv.d $w30, $w9, $w12
    \\790d3ad2 msubv.b $w11, $w7, $w13
    \\793252d2 msubv.h $w11, $w10, $w18
    \\79481992 msubv.w $w6, $w3, $w8
    \\79662752 msubv.d $w29, $w4, $w6
    \\7a1dcd12 div_s.b $w20, $w25, $w29
    \\7a3bb6d2 div_s.h $w27, $w22, $w27
    \\7a40bb52 div_s.w $w13, $w23, $w0
    \\7a6b6092 div_s.d $w2, $w12, $w11
    \\7a97ee92 div_u.b $w26, $w29, $w23
    \\7aaccdd2 div_u.h $w23, $w25, $w12
    \\7ac03292 div_u.w $w10, $w6, $w0
    \\7af92d12 div_u.d $w20, $w5, $w25
    \\7b10ab12 mod_s.b $w12, $w21, $w16
    \\7b2a3c52 mod_s.h $w17, $w7, $w10
    \\7b554652 mod_s.w $w25, $w8, $w21
    \\7b6bddd2 mod_s.d $w23, $w27, $w11
    \\7b8b6e52 mod_u.b $w25, $w13, $w11
    \\7bb3a912 mod_u.h $w4, $w21, $w19
    \\7bc03792 mod_u.w $w30, $w6, $w0
    \\7bee1d92 mod_u.d $w22, $w3, $w14
    \\78359c53 dotp_s.h $w17, $w19, $w21
    \\784bcb53 dotp_s.w $w13, $w25, $w11
    \\787fc113 dotp_s.d $w4, $w24, $w31
    \\78b93b53 dotp_u.h $w13, $w7, $w25
    \\78c63853 dotp_u.w $w1, $w7, $w6
    \\78fc83d3 dotp_u.d $w15, $w16, $w28
    \\792c1e53 dpadd_s.h $w25, $w3, $w12
    \\79460613 dpadd_s.w $w24, $w0, $w6
    \\79718413 dpadd_s.d $w16, $w16, $w17
    \\79a6d553 dpadd_u.h $w21, $w26, $w6
    \\79c22713 dpadd_u.w $w28, $w4, $w2
    \\79f85613 dpadd_u.d $w24, $w10, $w24
    \\7a3f5793 dpsub_s.h $w30, $w10, $w31
    \\7a5fd8d3 dpsub_s.w $w3, $w27, $w31
    \\7a799693 dpsub_s.d $w26, $w18, $w25
    \\7ab2bcd3 dpsub_u.h $w19, $w23, $w18
    \\7ad28f93 dpsub_u.w $w30, $w17, $w18
    \\7ae00c93 dpsub_u.d $w18, $w1, $w0
    \\780a13d4 sld.b $w15, $w2[$10]
    \\7823c694 sld.h $w26, $w24[$3]
    \\7843cd14 sld.w $w20, $w25[$3]
    \\786e2514 sld.d $w20, $w4[$14]
    \\7890f6d4 splat.b $w27, $w30[$16]
    \\78a613d4 splat.h $w15, $w2[$6]
    \\78cf4f54 splat.w $w29, $w9[$15]
    \\78fa19d4 splat.d $w7, $w3[$26]
    \\790d3f54 pckev.b $w29, $w7, $w13
    \\7929b0d4 pckev.h $w3, $w22, $w9
    \\795cb9d4 pckev.w $w7, $w23, $w28
    \\797dd214 pckev.d $w8, $w26, $w29
    \\7997d414 pckod.b $w16, $w26, $w23
    \\79a89214 pckod.h $w8, $w18, $w8
    \\79c7f3d4 pckod.w $w15, $w30, $w7
    \\79f1b4d4 pckod.d $w19, $w22, $w17
    \\7a116454 ilvl.b $w17, $w12, $w17
    \\7a2f63d4 ilvl.h $w15, $w12, $w15
    \\7a431314 ilvl.w $w12, $w2, $w3
    \\7a708814 ilvl.d $w0, $w17, $w16
    \\7a820ed4 ilvr.b $w27, $w1, $w2
    \\7ab17194 ilvr.h $w6, $w14, $w17
    \\7aca2914 ilvr.w $w4, $w5, $w10
    \\7afebbd4 ilvr.d $w15, $w23, $w30
    \\7b0db794 ilvev.b $w30, $w22, $w13
    \\7b3fad54 ilvev.h $w21, $w21, $w31
    \\7b472214 ilvev.w $w8, $w4, $w7
    \\7b7c6f14 ilvev.d $w28, $w13, $w28
    \\7b9886d4 ilvod.b $w27, $w16, $w24
    \\7ba9ba54 ilvod.h $w9, $w23, $w9
    \\7bcb9514 ilvod.w $w20, $w18, $w11
    \\7be6bed4 ilvod.d $w27, $w23, $w6
    \\7805a755 vshf.b $w29, $w20, $w5
    \\783fd955 vshf.h $w5, $w27, $w31
    \\78409f55 vshf.w $w29, $w19, $w0
    \\786d9915 vshf.d $w4, $w19, $w13
    \\789f9955 srar.b $w5, $w19, $w31
    \\78a99515 srar.h $w20, $w18, $w9
    \\78d4b395 srar.w $w14, $w22, $w20
    \\78f43dd5 srar.d $w23, $w7, $w20
    \\791c8f15 srlr.b $w28, $w17, $w28
    \\7934ecd5 srlr.h $w19, $w29, $w20
    \\794fcb95 srlr.w $w14, $w25, $w15
    \\7977b955 srlr.d $w5, $w23, $w23
    \\7a39b855 hadd_s.h $w1, $w23, $w25
    \\7a576615 hadd_s.w $w24, $w12, $w23
    \\7a6b4e15 hadd_s.d $w24, $w9, $w11
    \\7abd2ad5 hadd_u.h $w11, $w5, $w29
    \\7ace0c95 hadd_u.w $w18, $w1, $w14
    \\7af250d5 hadd_u.d $w3, $w10, $w18
    \\7b24d855 hsub_s.h $w1, $w27, $w4
    \\7b552cd5 hsub_s.w $w19, $w5, $w21
    \\7b668955 hsub_s.d $w5, $w17, $w6
    \\7ba12d15 hsub_u.h $w20, $w5, $w1
    \\7bdb3255 hsub_u.w $w9, $w6, $w27
    \\7bff73d5 hsub_u.d $w15, $w14, $w31
    \\7819ed5a fcaf.w $w21, $w29, $w25
    \\7835ad9a fcaf.d $w22, $w21, $w21
    \\785ffa1a fcun.w $w8, $w31, $w31
    \\787a111a fcun.d $w4, $w2, $w26
    \\7898059a fceq.w $w22, $w0, $w24
    \\78a1e95a fceq.d $w5, $w29, $w1
    \\78c705da fcueq.w $w23, $w0, $w7
    \\78e9d69a fcueq.d $w26, $w26, $w9
    \\791853da fclt.w $w15, $w10, $w24
    \\792da29a fclt.d $w10, $w20, $w13
    \\7952de1a fcult.w $w24, $w27, $w18
    \\797e1c5a fcult.d $w17, $w3, $w30
    \\79933cda fcle.w $w19, $w7, $w19
    \\79a35a5a fcle.d $w9, $w11, $w3
    \\79de0f5a fcule.w $w29, $w1, $w30
    \\79e6a09a fcule.d $w2, $w20, $w6
    \\7a165b1a fsaf.w $w12, $w11, $w22
    \\7a3e7b5a fsaf.d $w13, $w15, $w30
    \\7a4be39a fsun.w $w14, $w28, $w11
    \\7a6bcc5a fsun.d $w17, $w25, $w11
    \\7a90f4da fseq.w $w19, $w30, $w16
    \\7ab5cfda fseq.d $w31, $w25, $w21
    \\7acef15a fsueq.w $w5, $w30, $w14
    \\7aed1e5a fsueq.d $w25, $w3, $w13
    \\7b11c21a fslt.w $w8, $w24, $w17
    \\7b2078da fslt.d $w3, $w15, $w0
    \\7b5cbf9a fsult.w $w30, $w23, $w28
    \\7b6ad3da fsult.d $w15, $w26, $w10
    \\7b94569a fsle.w $w26, $w10, $w20
    \\7ba8825a fsle.d $w9, $w16, $w8
    \\7bc91c5a fsule.w $w17, $w3, $w9
    \\7bed02da fsule.d $w11, $w0, $w13
    \\7805425b fadd.w $w9, $w8, $w5
    \\78268d9b fadd.d $w22, $w17, $w6
    \\7845ef9b fsub.w $w30, $w29, $w5
    \\786c0cdb fsub.d $w19, $w1, $w12
    \\7885669b fmul.w $w26, $w12, $w5
    \\78a26f1b fmul.d $w28, $w13, $w2
    \\78cafe9b fdiv.w $w26, $w31, $w10
    \\78f3a4db fdiv.d $w19, $w20, $w19
    \\7913265b fmadd.w $w25, $w4, $w19
    \\7937275b fmadd.d $w29, $w4, $w23
    \\7946411b fmsub.w $w4, $w8, $w6
    \\7967ee5b fmsub.d $w25, $w29, $w7
    \\79d8071b fexp2.w $w28, $w0, $w24
    \\79f27f9b fexp2.d $w30, $w15, $w18
    \\7a00e9db fexdo.h $w7, $w29, $w0
    \\7a324b5b fexdo.w $w13, $w9, $w18
    \\7a959e1b ftq.h $w24, $w19, $w21
    \\7ab02e5b ftq.w $w25, $w5, $w16
    \\7b18631b fmin.w $w12, $w12, $w24
    \\7b33a9db fmin.d $w7, $w21, $w19
    \\7b55f45b fmin_a.w $w17, $w30, $w21
    \\7b65c71b fmin_a.d $w28, $w24, $w5
    \\7b86499b fmax.w $w6, $w9, $w6
    \\7bab5a1b fmax.d $w8, $w11, $w11
    \\7bc2cb1b fmax_a.w $w12, $w25, $w2
    \\7be62f5b fmax_a.d $w29, $w5, $w6
    \\784a139c fcor.w $w14, $w2, $w10
    \\787ad9dc fcor.d $w7, $w27, $w26
    \\789ba91c fcune.w $w4, $w21, $w27
    \\78a96a1c fcune.d $w8, $w13, $w9
    \\78d5f61c fcne.w $w24, $w30, $w21
    \\78f9069c fcne.d $w26, $w0, $w25
    \\79017d1c mul_q.h $w20, $w15, $w1
    \\792cac1c mul_q.w $w16, $w21, $w12
    \\795c9d5c madd_q.h $w21, $w19, $w28
    \\796dc19c madd_q.w $w6, $w24, $w13
    \\7986955c msub_q.h $w21, $w18, $w6
    \\79b3829c msub_q.w $w10, $w16, $w19
    \\7a49b39c fsor.w $w14, $w22, $w9
    \\7a61631c fsor.d $w12, $w12, $w1
    \\7a882b1c fsune.w $w12, $w5, $w8
    \\7abaf3dc fsune.d $w15, $w30, $w26
    \\7ac5ad5c fsne.w $w21, $w21, $w5
    \\7afd8ddc fsne.d $w23, $w17, $w29
    \\7b08e1dc mulr_q.h $w7, $w28, $w8
    \\7b3023dc mulr_q.w $w15, $w4, $w16
    \\7b49aa9c maddr_q.h $w10, $w21, $w9
    \\7b7201dc maddr_q.w $w7, $w0, $w18
    \\7b977ddc msubr_q.h $w23, $w15, $w23
    \\7ba45a9c msubr_q.w $w10, $w11, $w4
    \\78191746 addvi.b $w29, $w2, 25
    \\783342c6 addvi.h $w11, $w8, 19
    \\784a0e06 addvi.w $w24, $w1, 10
    \\787dd306 addvi.d $w12, $w26, 29
    \\78984886 subvi.b $w2, $w9, 24
    \\78abc9c6 subvi.h $w7, $w25, 11
    \\78d04546 subvi.w $w21, $w8, 16
    \\78e3abc6 subvi.d $w15, $w21, 3
    \\79194886 maxi_s.b $w2, $w9, -7
    \\793e37c6 maxi_s.h $w31, $w6, -2
    \\795ad586 maxi_s.w $w22, $w26, -6
    \\797dfc86 maxi_s.d $w18, $w31, -3
    \\7987de86 maxi_u.b $w26, $w27, 7
    \\79bba9c6 maxi_u.h $w7, $w21, 27
    \\79d40e86 maxi_u.w $w26, $w1, 20
    \\79fb90c6 maxi_u.d $w3, $w18, 27
    \\7a13a606 mini_s.b $w24, $w20, -13
    \\7a277906 mini_s.h $w4, $w15, 7
    \\7a597f06 mini_s.w $w28, $w15, -7
    \\7a66f0c6 mini_s.d $w3, $w30, 6
    \\7a999bc6 mini_u.b $w15, $w19, 25
    \\7ab723c6 mini_u.h $w15, $w4, 23
    \\7ace5686 mini_u.w $w26, $w10, 14
    \\7ae43e86 mini_u.d $w26, $w7, 4
    \\78074187 ceqi.b $w6, $w8, 7
    \\78320747 ceqi.h $w29, $w0, -14
    \\78419bc7 ceqi.w $w15, $w19, 1
    \\78645d07 ceqi.d $w20, $w11, 4
    \\7919e707 clti_s.b $w28, $w28, -7
    \\792eb247 clti_s.h $w9, $w22, 14
    \\79419887 clti_s.w $w2, $w19, 1
    \\7973a747 clti_s.d $w29, $w20, -13
    \\7989fd07 clti_u.b $w20, $w31, 9
    \\79ac6f87 clti_u.h $w30, $w13, 12
    \\79cc1c87 clti_u.w $w18, $w3, 12
    \\79feb507 clti_u.d $w20, $w22, 30
    \\7a0c5847 clei_s.b $w1, $w11, 12
    \\7a2363c7 clei_s.h $w15, $w12, 3
    \\7a549987 clei_s.w $w6, $w19, -12
    \\7a68d447 clei_s.d $w17, $w26, 8
    \\7a9ae547 clei_u.b $w21, $w28, 26
    \\7aae5147 clei_u.h $w5, $w10, 14
    \\7acc3cc7 clei_u.w $w19, $w7, 12
    \\7aef5c47 clei_u.d $w17, $w11, 15
    \\7b117c87 ldi.b $w18, -465
    \\7aed75e0 ld.b $w23, -275($14)
    \\7b7174e4 st.b $w19, -143($14)
    \\4711c3dc bz.b $w17, -61584
    \\47856ce9 bnz.b $w5, 111524
    \\7871e109 slli.b $w4, $w28, 1
    \\78f40089 srai.b $w2, $w0, 4
    \\7971dc09 srli.b $w16, $w27, 1
    \\79f39289 bclri.b $w10, $w18, 3
    \\7a745bc9 bseti.b $w15, $w11, 4
    \\7af25849 bnegi.b $w1, $w11, 2
    \\7b76e889 binsli.b $w2, $w29, 6
    \\7bf0f809 binsri.b $w0, $w31, 0
    \\787522ca sat_s.b $w11, $w4, 5
    \\78f0f50a sat_u.b $w20, $w30, 0
    \\79725c8a srari.b $w18, $w11, 2
    \\79f3d9ca srlri.b $w7, $w27, 3
    \\78078719 sldi.b $w28, $w16[7]
    \\7847fc19 splati.b $w16, $w31[7]
    \\788187d9 copy_s.b $31, $w16[1]
    \\78ce1b19 copy_u.b $12, $w3[14]
    \\790a4ad9 insert.b $w11[10], $9
    \\794fd859 insve.b $w1[15], $w27[0]
    \\7b00871e fill.b $w28, $16
    \\7b04205e pcnt.b $w1, $w4
    \\7b0859de nloc.b $w7, $w11
    \\7b0c4bde nlzc.b $w15, $w9
    \\7b33e0c7 ldi.h $w3, -388
    \\7a56a6e1 ld.h $w27, -852($20)
    \\79fc2c25 st.h $w16, 1016($5)
    \\472a41fa bz.h $w10, 67560
    \\47b0ff0c bnz.h $w16, -976
    \\786efa89 slli.h $w10, $w31, 14
    \\78eda0c9 srai.h $w3, $w20, 13
    \\7966bf49 srli.h $w29, $w23, 6
    \\79ef4089 bclri.h $w2, $w8, 15
    \\7a6e4a09 bseti.h $w8, $w9, 14
    \\7ae70089 bnegi.h $w2, $w0, 7
    \\7b624e89 binsli.h $w26, $w9, 2
    \\7bef9e49 binsri.h $w25, $w19, 15
    \\786126ca sat_s.h $w27, $w4, 1
    \\78e8938a sat_u.h $w14, $w18, 8
    \\796d79ca srari.h $w7, $w15, 13
    \\79e72f4a srlri.h $w29, $w5, 7
    \\78259dd9 sldi.h $w23, $w19[5]
    \\78621359 splati.h $w13, $w2[2]
    \\78a51e59 copy_s.h $25, $w3[5]
    \\78e6ead9 copy_u.h $11, $w29[6]
    \\7926c359 insert.h $w13[6], $24
    \\7963d0d9 insve.h $w3[3], $w26[0]
    \\7b017d9e fill.h $w22, $15
    \\7b0552de pcnt.h $w11, $w10
    \\7b096f9e nloc.h $w30, $w13
    \\7b0d6e5e nlzc.h $w25, $w13
    \\7b53bf47 ldi.w $w29, -393
    \\7993ffa2 ld.w $w30, 1612($31)
    \\79e56ae6 st.w $w11, 1940($13)
    \\4758569e bz.w $w24, 88696
    \\47c49825 bnz.w $w4, -106348
    \\7851bc49 slli.w $w17, $w23, 17
    \\78d05849 srai.w $w1, $w11, 16
    \\79516e49 srli.w $w25, $w13, 17
    \\79c3b989 bclri.w $w6, $w23, 3
    \\7a48ba49 bseti.w $w9, $w23, 8
    \\7ac13bc9 bnegi.w $w15, $w7, 1
    \\7b5cc509 binsli.w $w20, $w24, 28
    \\7bd4c149 binsri.w $w5, $w24, 20
    \\78531c0a sat_s.w $w16, $w3, 19
    \\78df7e4a sat_u.w $w25, $w15, 31
    \\7949608a srari.w $w2, $w12, 9
    \\79cd120a srlri.w $w8, $w2, 13
    \\7833d4d9 sldi.w $w19, $w26[3]
    \\78724799 splati.w $w30, $w8[2]
    \\78b3e519 copy_s.w $20, $w28[3]
    \\78f26a59 copy_u.w $9, $w13[2]
    \\79334719 insert.w $w28[3], $8
    \\79727619 insve.w $w24[2], $w14[0]
    \\7b02919e fill.w $w6, $18
    \\7b06b5de pcnt.w $w23, $w22
    \\7b0a435e nloc.w $w13, $w8
    \\7b0e089e nlzc.w $w2, $w1
    \\7b60bf87 ldi.d $w30, 23
    \\7a896ce3 ld.d $w19, -3000($13)
    \\7afabda7 st.d $w22, -2096($23)
    \\476f04e8 bz.d $w15, 5024
    \\47e55afc bnz.d $w5, 93168
    \\783fc9c9 slli.d $w7, $w25, 63
    \\78b1f8c9 srai.d $w3, $w31, 49
    \\793f9549 srli.d $w21, $w18, 63
    \\79947449 bclri.d $w17, $w14, 20
    \\7a3c6649 bseti.d $w25, $w12, 60
    \\7a9eb289 bnegi.d $w10, $w22, 30
    \\7b36a949 binsli.d $w5, $w21, 54
    \\7ba0f249 binsri.d $w9, $w30, 32
    \\78320cca sat_s.d $w19, $w1, 50
    \\7888b9ca sat_u.d $w7, $w23, 8
    \\79068e4a srari.d $w25, $w17, 6
    \\79a6fe0a srlri.d $w24, $w31, 38
    \\7839a799 sldi.d $w30, $w20[1]
    \\78780919 splati.d $w4, $w1[0]
    \\78b9a599 copy_s.d $22, $w20[1]
    \\79395cd9 insert.d $w19[1], $11
    \\7979af99 insve.d $w30[1], $w21[0]
    \\7b030dde fill.d $w23, $1
    \\7b07235e pcnt.d $w13, $w4
    \\7b0bd0de nloc.d $w3, $w26
    \\7b0f269e nlzc.d $w26, $w4
    \\78ed2440 andi.b $w17, $w4, 237
    \\79c5c700 ori.b $w28, $w24, 197
    \\7a8b4080 nori.b $w2, $w8, 139
    \\7bb8fcc0 xori.b $w19, $w31, 184
    \\784c0f81 bmnzi.b $w30, $w1, 76
    \\79748b01 bmzi.b $w12, $w17, 116
    \\7a787401 bseli.b $w16, $w14, 120
    \\7801c802 shf.b $w0, $w25, 1
    \\7928fbc2 shf.h $w15, $w31, 40
    \\7ab18542 shf.w $w21, $w16, 177
    \\7814099e and.v $w6, $w1, $w20
    \\782acb5e or.v $w13, $w25, $w10
    \\784a531e nor.v $w12, $w10, $w10
    \\7872fd5e xor.v $w21, $w31, $w18
    \\7892d5de bmnz.v $w23, $w26, $w18
    \\78affdde bmz.v $w23, $w31, $w15
    \\78d4bbde bsel.v $w15, $w23, $w20
    \\7b2042de fclass.w $w11, $w8
    \\7b21211e fclass.d $w4, $w4
    \\7b22999e ftrunc_s.w $w6, $w19
    \\7b23e1de ftrunc_s.d $w7, $w28
    \\7b24179e ftrunc_u.w $w30, $w2
    \\7b25d29e ftrunc_u.d $w10, $w26
    \\7b261f9e fsqrt.w $w30, $w3
    \\7b27859e fsqrt.d $w22, $w16
    \\7b28ce5e frsqrt.w $w25, $w25
    \\7b29841e frsqrt.d $w16, $w16
    \\7b2aa5de frcp.w $w23, $w20
    \\7b2baade frcp.d $w11, $w21
    \\7b2c435e frint.w $w13, $w8
    \\7b2d469e frint.d $w26, $w8
    \\7b2e545e flog2.w $w17, $w10
    \\7b2f621e flog2.d $w8, $w12
    \\7b30961e fexupl.w $w24, $w18
    \\7b315b9e fexupl.d $w14, $w11
    \\7b32f01e fexupr.w $w0, $w30
    \\7b338a1e fexupr.d $w8, $w17
    \\7b34d45e ffql.w $w17, $w26
    \\7b35cc1e ffql.d $w16, $w25
    \\7b36461e ffqr.w $w24, $w8
    \\7b3750de ffqr.d $w3, $w10
    \\7b3811de ftint_s.w $w7, $w2
    \\7b39931e ftint_s.d $w12, $w18
    \\7b3a3d9e ftint_u.w $w22, $w7
    \\7b3bae5e ftint_u.d $w25, $w21
    \\7b3cf05e ffint_s.w $w1, $w30
    \\7b3dba9e ffint_s.d $w10, $w23
    \\7b3e991e ffint_u.w $w4, $w19
    \\7b3f971e ffint_u.d $w28, $w18
    \\78becb99 move.v $w14, $w25
    \\783e4999 ctcmsa $6, $9
    \\787e1e19 cfcmsa $24, $3
    \\4572cb35 bz.v $w18, -54060
    \\45fcd9a4 bnz.v $w28, -39280
    \\7e1f3010 addu.qb $6, $16, $31
    \\7ce9d850 subu.qb $27, $7, $9
    \\7c31a110 addu_s.qb $20, $1, $17
    \\7e394950 subu_s.qb $9, $17, $25
    \\7e8e8990 muleu_s.ph.qbl $17, $20, $14
    \\7fcc29d0 muleu_s.ph.qbr $5, $30, $12
    \\7e03ba10 addu.ph $23, $16, $3
    \\7c804a50 subu.ph $9, $4, $0
    \\7ca09a90 addq.ph $19, $5, $0
    \\7ebe5ad0 subq.ph $11, $21, $30
    \\7d9a4310 addu_s.ph $8, $12, $26
    \\7c5af350 subu_s.ph $30, $2, $26
    \\7f23b390 addq_s.ph $22, $25, $3
    \\7e116bd0 subq_s.ph $13, $16, $17
    \\7e4f6410 addsc $12, $18, $15
    \\7c6be450 addwc $28, $3, $11
    \\7d470c90 modsub $1, $10, $7
    \\7e362590 addq_s.w $4, $17, $22
    \\7e640dd0 subq_s.w $1, $19, $4
    \\7c0def10 muleq_s.w.phl $29, $0, $13
    \\7ee02750 muleq_s.w.phr $4, $23, $0
    \\7dff8790 mulq_s.ph $16, $15, $31
    \\7e66cfd0 mulq_rs.ph $25, $19, $6
    \\7f20f510 raddu.w.qb $30, $25
    \\7f500011 cmpu.eq.qb $26, $16
    \\7c200051 cmpu.lt.qb $1, $0
    \\7d2e0091 cmpu.le.qb $9, $14
    \\7e980211 cmp.eq.ph $20, $24
    \\7ef10251 cmp.lt.ph $23, $17
    \\7efc0291 cmp.le.ph $23, $28
    \\7e768f91 precr_sra.ph.w $22, $19, 17
    \\7e8437d1 precr_sra_r.ph.w $4, $20, 6
    \\7ead80d1 pick.qb $16, $21, $13
    \\7da35911 cmpgu.eq.qb $11, $13, $3
    \\7e6d4151 cmpgu.lt.qb $8, $19, $13
    \\7ec65991 cmpgu.le.qb $11, $22, $6
    \\7d374ad1 pick.ph $9, $9, $23
    \\7d7bb311 precrq.qb.ph $22, $11, $27
    \\7c190b51 precr.qb.ph $1, $0, $25
    \\7f261b91 packrl.ph $3, $25, $6
    \\7da1a3d1 precrqu_s.qb.ph $20, $13, $1
    \\7e845d11 precrq.ph.w $11, $20, $4
    \\7e9b3551 precrq_rs.ph.w $6, $20, $27
    \\7ddff611 cmpgdu.eq.qb $30, $14, $31
    \\7d71d651 cmpgdu.lt.qb $26, $11, $17
    \\7f142691 cmpgdu.le.qb $4, $24, $20
    \\7c165852 absq_s.qb $11, $22
    \\7c0900d2 replv.qb $0, $9
    \\7c03c112 precequ.ph.qbl $24, $3
    \\7c166952 precequ.ph.qbr $13, $22
    \\7c1be192 precequ.ph.qbla $28, $27
    \\7c0739d2 precequ.ph.qbra $7, $7
    \\7c1bea52 absq_s.ph $29, $27
    \\7c1aead2 replv.ph $29, $26
    \\7c0ec312 preceq.w.phl $24, $14
    \\7c02c352 preceq.w.phr $24, $2
    \\7c1c1452 absq_s.w $2, $28
    \\7c12e6d2 bitrev $28, $18
    \\7c031712 preceu.ph.qbl $2, $3
    \\7c09a752 preceu.ph.qbr $20, $9
    \\7c15ef92 preceu.ph.qbla $29, $21
    \\7c1487d2 preceu.ph.qbra $16, $20
    \\7cf06092 repl.qb $12, 240
    \\7c6bca92 repl.ph $25, 107
    \\7c3f4013 shll.qb $8, $31, 1
    \\7c4b7053 shrl.qb $14, $11, 2
    \\7c863913 shra.qb $7, $6, 4
    \\7c448153 shra_r.qb $16, $4, 2
    \\7d151213 shll.ph $2, $21, 8
    \\7cddb253 shra.ph $22, $29, 6
    \\7cdb0313 shll_s.ph $0, $27, 6
    \\7cf1fb53 shra_r.ph $31, $17, 7
    \\7dc62653 shrl.ph $4, $6, 14
    \\7c8ffd13 shll_s.w $31, $15, 4
    \\7c83fd53 shra_r.w $31, $3, 4
    \\7d774893 shllv.qb $9, $23, $11
    \\7c5530d3 shrlv.qb $6, $21, $2
    \\7e4eb193 shrav.qb $22, $14, $18
    \\7d7a39d3 shrav_r.qb $7, $26, $11
    \\7fa1c293 shllv.ph $24, $1, $29
    \\7ca4fad3 shrav.ph $31, $4, $5
    \\7d946b93 shllv_s.ph $13, $20, $12
    \\7c18dbd3 shrav_r.ph $27, $24, $0
    \\7e34ad93 shllv_s.w $21, $20, $17
    \\7d6d6dd3 shrav_r.w $13, $13, $11
    \\7faa46d3 shrlv.ph $8, $10, $29
    \\7d111018 adduh.qb $2, $8, $17
    \\7e163858 subuh.qb $7, $16, $22
    \\7e6cb098 adduh_r.qb $22, $19, $12
    \\7c8d00d8 subuh_r.qb $0, $4, $13
    \\7e7aba18 addqh.ph $23, $19, $26
    \\7d246258 subqh.ph $12, $9, $4
    \\7f778a98 addqh_r.ph $17, $27, $23
    \\7e3dd2d8 subqh_r.ph $26, $17, $29
    \\7ce64318 mul.ph $8, $7, $6
    \\7f4fb398 mul_s.ph $22, $26, $15
    \\7cf2fc18 addqh.w $31, $7, $18
    \\7e453c58 subqh.w $7, $18, $5
    \\7ddeec98 addqh_r.w $29, $14, $30
    \\7d9ac4d8 subqh_r.w $24, $12, $26
    \\7f847598 mulq_s.w $14, $28, $4
    \\7f55bdd8 mulq_rs.w $23, $26, $21
    \\7f911030 dpa.w.ph $ac2, $28, $17
    \\7c0f1070 dps.w.ph $ac2, $0, $15
    \\7f5700b0 mulsa.w.ph $ac0, $26, $23
    \\7e1808f0 dpau.h.qbl $ac1, $16, $24
    \\7e351930 dpaq_s.w.ph $ac3, $17, $21
    \\7cc60170 dpsq_s.w.ph $ac0, $6, $6
    \\7da519b0 mulsaq_s.w.ph $ac3, $13, $5
    \\7c3711f0 dpau.h.qbr $ac2, $1, $23
    \\7ec10230 dpax.w.ph $ac0, $22, $1
    \\7fc40a70 dpsx.w.ph $ac1, $30, $4
    \\7d5d12f0 dpsu.h.qbl $ac2, $10, $29
    \\7fc31330 dpaq_sa.l.w $ac2, $30, $3
    \\7c390b70 dpsq_sa.l.w $ac1, $1, $25
    \\7dc71bf0 dpsu.h.qbr $ac3, $14, $7
    \\7c9d0430 maq_sa.w.phl $ac0, $4, $29
    \\7dad1cb0 maq_sa.w.phr $ac3, $13, $13
    \\7ee91d30 maq_s.w.phl $ac3, $23, $9
    \\7cc51db0 maq_s.w.phr $ac3, $6, $5
    \\7d500630 dpaqx_s.w.ph $ac0, $10, $16
    \\7cfb1e70 dpsqx_s.w.ph $ac3, $7, $27
    \\7d211eb0 dpaqx_sa.w.ph $ac3, $9, $1
    \\7ee116f0 dpsqx_sa.w.ph $ac2, $23, $1
    \\7f461038 extr.w $6, $ac2, 26
    \\7e6700b8 extp $7, $ac0, 19
    \\7de70138 extr_r.w $7, $ac0, 15
    \\7e6801b8 extr_rs.w $8, $ac0, 19
    \\7df212b8 extpdp $18, $ac2, 15
    \\7faf1bb8 extr_s.h $15, $ac3, 29
    \\7f830878 extrv.w $3, $ac1, $28
    \\7faa00f8 extpv $10, $ac0, $29
    \\7d280178 extrv_r.w $8, $ac0, $9
    \\7f4909f8 extrv_rs.w $9, $ac1, $26
    \\7c071af8 extpdpv $7, $ac3, $0
    \\7cee0bf8 extrv_s.h $14, $ac1, $7
    \\7d401eb8 shilo $ac3, 20
    \\7c2016f8 shilov $ac2, $1
    \\7f2007f8 mthlip $25, $ac0
    \\7e67fcb8 rddsp $31, 615
    \\7c58f4f8 wrdsp $2, 798
    \\7e7a2831 append $26, $19, 5
    \\7e0d3871 prepend $13, $16, 7
    \\7eba1c31 balign $26, $21, 3
    \\7d0d000c insv $13, $8
    \\7e79300a lwx $6, $25($19)
    \\7dd0890a lhx $17, $16($14)
    \\7f65b98a lbux $23, $5($27)
    \\041c7428 bposge32 118944
    \\02db1818 mult $ac3, $22, $27
    \\03871019 multu $ac2, $28, $7
    \\72630000 madd $ac0, $19, $3
    \\73140801 maddu $ac1, $24, $20
    \\71c61804 msub $ac3, $14, $6
    \\70541005 msubu $ac2, $2, $20
    \\0060b810 mfhi $23, $ac3
    \\00607012 mflo $14, $ac3
    \\00001011 mthi $0, $ac2
    \\03400013 mtlo $26, $ac0
    \\4600b015 recip.s $f0, $f22
    \\4620bbd5 recip.d $f15, $f23
    \\46009dd6 rsqrt.s $f23, $f19
    \\46201b56 rsqrt.d $f13, $f3
    \\4feb0500 lwxc1 $f20, $11($31)
    \\4c7601c1 ldxc1 $f7, $22($3)
    \\4e0d0145 luxc1 $f5, $13($16)
    \\4efb8808 swxc1 $f17, $27($23)
    \\4e45c809 sdxc1 $f25, $5($18)
    \\4f25300d suxc1 $f6, $5($25)
    \\46d58380 add.ps $f14, $f16, $f21
    \\46c9a081 sub.ps $f2, $f20, $f9
    \\46d29242 mul.ps $f9, $f18, $f18
    \\46c3f8ec pll.ps $f3, $f31, $f3
    \\46c82e6d plu.ps $f25, $f5, $f8
    \\46cd0d6e pul.ps $f21, $f1, $f13
    \\46daf02f puu.ps $f0, $f30, $f26
    \\46cb2558 addr.ps $f21, $f4, $f11
    \\46c8e15a mulr.ps $f5, $f28, $f8
    \\46c0e624 cvt.pw.ps $f24, $f28
    \\46803ee6 cvt.ps.pw $f27, $f7
    \\4604a726 cvt.ps.s $f28, $f20, $f4
    \\46c0b1e0 cvt.s.pu $f7, $f22
    \\46c039e8 cvt.s.pl $f7, $f7
    \\07221ebf bltzl $25, 31484
    \\04e3ec1b bgezl $7, -20372
    \\04d25463 bltzall $6, 86412
    \\0693c7ac bgezall $20, -57680
    \\58e0cf65 blezl $7, -49772
    \\5e2071dd bgtzl $17, 116596
    \\04100000 nal
    \\07481010 tgei $26, 4112
    \\0769c14b tgeiu $27, -16053
    \\058afd25 tlti $12, -731
    \\07ebdf9c tltiu $31, -8292
    \\070cf6a3 teqi $24, -2397
    \\04ce5540 tnei $6, 21824
    \\c814e77c lwc2 $20, -6276($0)
    \\dad6d3e4 ldc2 $22, -11292($22)
    \\eb9846f0 swc2 $24, 18160($28)
    \\f93d376e sdc2 $29, 14190($9)
    \\481ec800 mfc2 $30, $25
    \\485f7000 cfc2 $31, $14
    \\4890b000 mtc2 $16, $22, 0
    \\48d02000 ctc2 $16, $4
    \\4830c000 dmfc2 $16, $24
    \\48add801 dmtc2 $13, $27, 1
    \\406bd007 mfgc0 $11, $26, 7
    \\4078fa00 mtgc0 $24, $31
    \\406b3402 mfhgc0 $11, $6, 2
    \\4062b607 mthgc0 $2, $22, 7
    \\4075f900 dmfgc0 $21, $31
    \\40769b00 dmtgc0 $22, $19
    \\42000009 tlbgr
    \\4200000a tlbgwi
    \\4200000b tlbginv
    \\4200000c tlbginvf
    \\4200000e tlbgwr
    \\42000010 tlbgp
    \\420df828 hypcall 447
    \\42000003 tlbinv
    \\42000004 tlbinvf
    \\42000058 eretnc
    \\7cec302c lbe $12, 96($7)
    \\7d4ae12d lhe $10, -62($10)
    \\7ef7262f lwe $23, 76($23)
    \\7e0614a8 lbue $6, 41($16)
    \\7ec7ffa9 lhue $7, -1($22)
    \\7e01d82e lle $1, -80($16)
    \\7e12129c sbe $18, 37($16)
    \\7fe8061d she $8, 12($31)
    \\7c240b9f swe $4, 23($1)
    \\7d320e1e sce $18, 28($9)
    \\7d18d199 lwle $24, -93($8)
    \\7e05d31a lwre $5, -90($16)
    \\7f739ba1 swle $19, -201($27)
    \\7fd7f7a2 swre $23, -17($30)
    \\7edc3d9b cachee 28, 123($22)
    \\7ecd0aa3 prefe 13, 21($22)
    \\41640bc1 dmt $4
    \\41670be1 emt $7
    \\41640001 dvpe $4
    \\41600021 evpe
    \\7cc70008 fork $0, $6, $7
    \\7ee06009 yield $12, $23
    \\7ed31a41 dextm $19, $22, 9, 36
    \\7d24d042 dextu $4, $9, 33, 27
    \\7c8916c5 dinsm $9, $4, 27, 8
    \\7cabfd86 dinsu $11, $5, 54, 10
;

pub const release6 =
    \\461a3314 seleqz.s $f12, $f6, $f26
    \\462cfa14 seleqz.d $f8, $f31, $f12
    \\4601f957 selnez.s $f5, $f31, $f1
    \\46334157 selnez.d $f5, $f8, $f19
    \\460eac1d mina.s $f16, $f21, $f14
    \\46294c5d mina.d $f17, $f9, $f9
    \\461f0edf maxa.s $f27, $f1, $f31
    \\4625551f maxa.d $f20, $f10, $f5
    \\4600129b class.s $f10, $f2
    \\4620399b class.d $f6, $f7
    \\ee7e9a01 auipc $19, -26111
    \\ec3fd412 aluipc $1, -11246
    \\ec4662c8 addiupc $2, -423136
    \\ed655430 lapc $11, -700224
    \\ec09f08e lwpc $0, 508472
    \\ec97757a lwupc $4, -141848
    \\ef3bdb34 ldpc $25, -75360
    \\7ed5d260 align $26, $22, $21, 1
    \\7f20b2e4 dalign $22, $25, $0, 3
    \\7470bd48 daui $16, $3, 48456
    \\06a6b42b dahi $21, $21, 46123
    \\07be7801 dati $29, $29, 30721
    \\7d7a000f crc32b $26, $11, $26
    \\7d2c010f crc32cb $12, $9, $12
    \\7e0d004f crc32h $13, $16, $13
    \\7fdc014f crc32ch $28, $30, $28
    \\7eae008f crc32w $14, $21, $14
    \\7deb018f crc32cw $11, $15, $11
    \\7e1000cf crc32d $16, $16, $16
    \\7d6101cf crc32cd $1, $11, $1
    \\41600024 dvp
    \\41600004 evp
    \\7ea0003d ginvi $21
    \\7da000bd ginvt $13, 0
    \\04172f67 sigrie 12135
    \\f8057d27 jialc $5, 32039
    \\d81c6f88 jic $28, 28552
    \\d8020000 jrc $2
    \\f81a0000 jalrc $26
    \\20083dd0 beqzalc $8, 63296
    \\6016a3c9 bnezalc $22, -94428
    \\1804463b blezalc $4, 71916
    \\1c085694 bgtzalc $8, 88656
    \\1b5af70b bgezalc $26, -9172
    \\1d6be9f2 bltzalc $11, -22584
    \\581812fa blezc $24, 19432
    \\5a52a2e7 bgezc $18, -95332
    \\5c1e8715 bgtzc $30, -123820
    \\5c427f79 bltzc $2, 130532
    \\5865a155 bgec $3, $5, -96940
    \\5c65c974 bltc $3, $5, -55856
    \\1865d1d6 bgeuc $3, $5, -47272
    \\1c65230b bltuc $3, $5, 35884
    \\2065c5c4 beqc $3, $5, -59632
    \\606595e8 bnec $3, $5, -108640
    \\20a3c57a bovc $5, $3, -59928
    \\60a33c15 bnvc $5, $3, 61524
    \\daf7b06b beqzc $23, -2178644
    \\fa395f4e bnezc $17, -1737416
    \\4924dea2 bc2eqz $4, -34168
    \\49b69937 bc2nez $22, -105252
;

pub const octeon =
    \\72743828 baddu $7, $19, $20
    \\70f15811 v3mulu $11, $7, $17
    \\7205e010 vmm0 $28, $16, $5
    \\71c1280f vmulu $5, $14, $1
    \\7260202c pop $4, $19
    \\7140582d dpop $11, $10
    \\70d596ae seqi $21, $6, -422
    \\73beb36f snei $30, $29, -307
    \\73bf60b2 cins $31, $29, 2, 12
    \\73c9e073 cins32 $9, $30, 1, 28
    \\707954ba exts $25, $3, 18, 10
    \\71626e7b exts32 $2, $11, 25, 13
    \\70200008 mtm0 $1
    \\7020000c mtm1 $1
    \\71c0000d mtm2 $14
    \\73600009 mtp0 $27
    \\73e0000a mtp1 $31
    \\7080000b mtp2 $4
    \\703d0018 saa $29, ($1)
    \\72ab0019 saad $11, ($21)
    \\c80a1bce bbit0 $0, 10, 28472
    \\d855056a bbit032 $2, 21, 5544
    \\eafe0062 bbit1 $23, 30, 392
    \\fa8a3690 bbit132 $20, 10, 55872
    \\0000008f synciobdma
    \\0000018f syncs
    \\0000010f syncw
    \\0000014f syncws
;
