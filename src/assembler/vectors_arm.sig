//! Known encodings of 32-bit ARM for vectors_test.sig: nearly all that arm_table.sig has. Plain data; the
//! bytes were checked against another assembler.

pub const thumb =
    \\52eaef67 asrl r2, r7, #27
    \\5aea2d65 asrl r10, r5, r6
    \\aff32d80 aut r12, lr, sp
    \\57fb005f autg r5, r7, r0
    \\8447 blxns r0
    \\aff30f80 bti 
    \\52fb14bf bxaut r11, r2, r4
    \\3c47 bxns r7
    \\51ea7197 cinc r7, r1, vs
    \\51ea41ae cinv lr, r1, pl
    \\aff31680 clrbhb 
    \\9fe80fc0 clrm {r0, r1, r2, r3, lr, apsr}
    \\5bea1bb3 cneg r3, r11, eq
    \\c2fa83f4 crc32b r4, r2, r3
    \\dcfa84fa crc32cb r10, r12, r4
    \\d6fa96f2 crc32ch r2, r6, r6
    \\dafaa4f6 crc32cw r6, r10, r4
    \\cafa9cfc crc32h r12, r10, r12
    \\c0faa2f5 crc32w r5, r0, r2
    \\55eadb85 csel r5, r5, r11, le
    \\5fea4f9a cset r10, pl
    \\5fea2fa9 csetm r9, lo
    \\55ead293 csinc r3, r5, r2, le
    \\5beaa5a5 csinv r5, r11, r5, ge
    \\57eab5b1 csneg r1, r7, r5, lt
    \\aff3f080 dbg #0
    \\8ff70180 dcps1 
    \\8ff70280 dcps2 
    \\8ff70380 dcps3 
    \\4cf001e0 dls lr, r12
    \\17f001e0 dlstp.16 lr, r7
    \\27f001e0 dlstp.32 lr, r7
    \\35f001e0 dlstp.64 lr, r5
    \\02f001e0 dlstp.8 lr, r2
    \\def3008f eret 
    \\aff31080 esb 
    \\b8ba hlt #56
    \\0ff001e0 lctp 
    \\0ff0bbcf le lr, #-3958
    \\2ff0ebc8 le #-470
    \\1ff09bcc letp lr, #-2358
    \\50eacf45 lsll r0, r5, #19
    \\50ea0d77 lsll r0, r7, r7
    \\52ea5f17 lsrl r2, r7, #5
    \\aff31d80 pac r12, lr, sp
    \\aff30d80 pacbti r12, lr, sp
    \\64fb04fa pacg r10, r4, r4
    \\bff3448f pssbb 
    \\b1e900c0 rfe r1!
    \\1be800c0 rfedb r11
    \\99e900c0 rfeia r9
    \\10b6 setpan #0
    \\7fe97fe9 sg 
    \\58ea2daf sqrshr r8, r10
    \\5beaad83 sqrshrl r10, r3, #48, r8
    \\5cea7f2f sqshl r12, #9
    \\53eaff13 sqshll r2, r3, #7
    \\8de919c0 srs sp, #25
    \\ade90bc0 srs sp!, #11
    \\0de804c0 srsdb sp, #4
    \\2de812c0 srsdb sp!, #18
    \\59ea6f5f srshr r9, #21
    \\57eaef37 srshrl r6, r7, #15
    \\8de90ac0 srsia sp, #10
    \\ade90bc0 srsia sp!, #11
    \\2cf30001 ssat16 r1, #1, r12
    \\bff3408f ssbb 
    \\fede trap 
    \\aff31280 tsb csync
    \\47e800f5 tt r5, r7
    \\4ae880f8 tta r8, r10
    \\47e8c0f1 ttat r1, r7
    \\44e840fc ttt r12, r4
    \\59ea0daf uqrshl r9, r10
    \\5dea8d39 uqrshll r12, r9, #48, r3
    \\51ea4f5f uqshl r1, #21
    \\59eacf45 uqshll r8, r5, #19
    \\56ea5f1f urshr r6, #5
    \\59ea5f35 urshrl r8, r5, #13
    \\aaf3020b usat16 r11, #2, r10
    \\90ee0fef vabav.s16 lr, q0, q7
    \\acee03cf vabav.s32 r12, q6, q1
    \\80ee017f vabav.s8 r7, q0, q0
    \\96fe091f vabav.u16 r1, q3, q4
    \\acfe0fcf vabav.u32 r12, q6, q7
    \\8cfe0d7f vabav.u8 r7, q6, q6
    \\7fff8e4d vabd.f16 d20, d31, d14
    \\3effe6ad vabd.f16 q5, q15, q11
    \\f0eecf79 vabs.f16 s15, s30
    \\f5ff28f7 vabs.f16 d31, d24
    \\b5ff4a07 vabs.f16 q0, q5
    \\59ff993e vacge.f16 d19, d25, d9
    \\58fffc2e vacge.f16 q9, q12, q14
    \\35ffb7de vacgt.f16 d13, d21, d23
    \\34fff00e vacgt.f16 q0, q10, q8
    \\3cee048f vadc.i32 q4, q6, q2
    \\3eee0cdf vadci.i32 q6, q7, q6
    \\3efe48cf vadd.f16 q6, q7, r8
    \\7cee2859 vadd.f16 s11, s24, s17
    \\1cef0d6d vadd.f16 d6, d12, d13
    \\14ef420d vadd.f16 q0, q2, q1
    \\30ee446f vadd.f32 q3, q0, r4
    \\19ee462f vadd.i16 q1, q4, r6
    \\2bee40ef vadd.i32 q7, q5, r0
    \\05ee44af vadd.i8 q5, q2, r4
    \\11ee49cf vadd.s16 q6, q0, r9
    \\2dee4c6f vadd.s32 q3, q6, r12
    \\07ee4e6f vadd.s8 q3, q3, lr
    \\13ee420f vadd.u16 q0, q1, r2
    \\27ee44cf vadd.u32 q6, q3, r4
    \\0fee4a0f vadd.u8 q0, q7, r10
    \\a9ee042f vaddlv.s32 r2, r5, q2
    \\a9fe084f vaddlv.u32 r4, r5, q4
    \\d9ee20af vaddlva.s32 r10, r11, q0
    \\89fe22cf vaddlva.u32 r12, r1, q1
    \\f5ee022f vaddv.s16 r2, q1
    \\f9ee06af vaddv.s32 r10, q3
    \\f1ee084f vaddv.s8 r4, q4
    \\f5fe004f vaddv.u16 r4, q0
    \\f9fe002f vaddv.u32 r2, q0
    \\f1fe0e8f vaddv.u8 r8, q7
    \\f5ee2c4f vaddva.s16 r4, q6
    \\f9ee202f vaddva.s32 r2, q0
    \\f1ee260f vaddva.s8 r0, q3
    \\f5fe284f vaddva.u16 r4, q4
    \\f9fe266f vaddva.u32 r6, q3
    \\f1fe26af vaddva.u8 r10, q3
    \\13fe6ade vbrsr.16 q6, q1, r10
    \\27fe617e vbrsr.32 q3, q3, r1
    \\05fe60be vbrsr.8 q5, q2, r0
    \\cefcee68 vcadd.f16 q11, q15, q15, #90
    \\8cfdc0a8 vcadd.f16 q5, q14, q0, #270
    \\c3fc0d18 vcadd.f16 d17, d3, d13, #90
    \\83fda878 vcadd.f16 d7, d19, d24, #270
    \\9cfce6c8 vcadd.f32 q6, q14, q11, #90
    \\96fdca08 vcadd.f32 q0, q11, q5, #270
    \\d1fc2808 vcadd.f32 d16, d1, d24, #90
    \\9bfd2aa8 vcadd.f32 d10, d11, d26, #270
    \\16fe086f vcadd.i16 q3, q3, q4, #90
    \\1afe02ff vcadd.i16 q7, q5, q1, #270
    \\2cfe046f vcadd.i32 q3, q6, q2, #90
    \\2afe04bf vcadd.i32 q5, q5, q2, #270
    \\0cfe000f vcadd.i8 q0, q6, q0, #90
    \\02fe067f vcadd.i8 q3, q1, q3, #270
    \\52ef877e vceq.f16 d23, d18, d7
    \\f5ff2fd5 vceq.f16 d29, d31, #0.0
    \\5aef6a0e vceq.f16 q8, q5, q13
    \\f5ff60e5 vceq.f16 q15, q8, #0.0
    \\12ff25de vcge.f16 d13, d2, d21
    \\b5ff8ae4 vcge.f16 d14, d10, #0.0
    \\52ff408e vcge.f16 q12, q1, q0
    \\f5ffcee4 vcge.f16 q15, q7, #0.0
    \\37ff881e vcgt.f16 d1, d23, d8
    \\f5ff2864 vcgt.f16 d22, d24, #0.0
    \\76ff660e vcgt.f16 q8, q3, q11
    \\b5ff64c4 vcgt.f16 q6, q10, #0.0
    \\b5ff88f5 vcle.f16 d15, d8, #0.0
    \\b5ffe265 vcle.f16 q3, q9, #0.0
    \\b5ff2f86 vclt.f16 d8, d31, #0.0
    \\b5ff6426 vclt.f16 q1, q10, #0.0
    \\28fc62c8 vcmla.f16 q6, q4, q9, #0
    \\5afec308 vcmla.f16 q8, q13, d3[0], #90
    \\effda7c8 vcmla.f16 d28, d31, d23, #270
    \\37feab18 vcmla.f16 d1, d23, d11[1], #270
    \\fefc6cc8 vcmla.f32 q14, q7, q14, #90
    \\acfec508 vcmla.f32 q0, q14, d5[0], #180
    \\79fc0af8 vcmla.f32 d31, d9, d10, #0
    \\d4fea318 vcmla.f32 d17, d20, d19[0], #90
    \\3ffe040f vcmp.f16 eq, q7, q2
    \\35fec00f vcmp.f16 ne, q2, r0
    \\b4ee6459 vcmp.f16 s10, s9
    \\b5ee4079 vcmp.f16 s14, #0.0
    \\33ee051f vcmp.f32 gt, q1, q2
    \\33ee6c1f vcmp.f32 gt, q1, r12
    \\13fe060f vcmp.i16 eq, q1, q3
    \\11fe420f vcmp.i16 eq, q0, r2
    \\27fe020f vcmp.i32 eq, q3, q1
    \\27fe400f vcmp.i32 eq, q3, r0
    \\09fe8a0f vcmp.i8 ne, q4, q5
    \\0dfec10f vcmp.i8 ne, q6, r1
    \\11fe8d1f vcmp.s16 le, q0, q6
    \\15fee11f vcmp.s16 le, q2, r1
    \\29fe0e1f vcmp.s32 ge, q4, q7
    \\25fe691f vcmp.s32 gt, q2, r9
    \\0bfe0f1f vcmp.s8 gt, q5, q7
    \\0dfe691f vcmp.s8 gt, q6, r9
    \\13fe090f vcmp.u16 cs, q1, q4
    \\1ffe6a0f vcmp.u16 cs, q7, r10
    \\25fe090f vcmp.u32 cs, q2, q4
    \\2dfee30f vcmp.u32 hi, q6, r3
    \\0ffe870f vcmp.u8 hi, q7, q3
    \\0bfe630f vcmp.u8 cs, q5, r3
    \\b4eee6f9 vcmpe.f16 s30, s13
    \\f5eec0b9 vcmpe.f16 s23, #0.0
    \\30ee0e7e vcmul.f16 q3, q0, q7, #180
    \\3cfe04ae vcmul.f32 q5, q6, q2, #0
    \\16f001e8 vctp.16 r6
    \\25f001e8 vctp.32 r5
    \\31f001e8 vctp.64 r1
    \\06f001e8 vctp.8 r6
    \\b6ff4ad6 vcvt.bf16.f32 d13, q5
    \\b7ff2ce6 vcvt.f16.s16 d14, d28
    \\f7ef1c8c vcvt.f16.s16 d24, d12, #9
    \\b7ff6486 vcvt.f16.s16 q4, q10
    \\feef542c vcvt.f16.s16 q9, q2, #2
    \\b8eec5c9 vcvt.f16.s32 s24, s10
    \\f7ff8196 vcvt.f16.u16 d25, d1
    \\bcff1edc vcvt.f16.u16 d13, d14, #4
    \\b7ffeec6 vcvt.f16.u16 q6, q15
    \\f6ff78ac vcvt.f16.u16 q13, q12, #10
    \\b8ee4049 vcvt.f16.u32 s8, s0
    \\b7ff0a57 vcvt.s16.f16 d5, d10
    \\fdef13ed vcvt.s16.f16 d30, d3, #3
    \\f7ff6c27 vcvt.s16.f16 q9, q14
    \\f7ef568d vcvt.s16.f16 q12, q3, #9
    \\bdeeee89 vcvt.s32.f16 s16, s29
    \\f7ffa047 vcvt.u16.f16 d20, d16
    \\f9ff366d vcvt.u16.f16 d22, d22, #7
    \\b7ffc0a7 vcvt.u16.f16 q5, q0
    \\b9ff76ad vcvt.u16.f16 q5, q11, #7
    \\fceeca59 vcvt.u32.f16 s11, s20
    \\b7ff08e0 vcvta.s16.f16 d14, d8
    \\b7ff46c0 vcvta.s16.f16 q6, q3
    \\bcfec8d9 vcvta.s32.f16 s26, s16
    \\f7ff8d40 vcvta.u16.f16 d20, d13
    \\f7ffc220 vcvta.u16.f16 q9, q1
    \\bcfe47a9 vcvta.u32.f16 s20, s14
    \\f3ee6d99 vcvtb.bf16.f32 s19, s27
    \\3fee036e vcvtb.f16.f32 q3, q1
    \\f3ee6eea vcvtb.f16.f32 s29, s29
    \\f3ee4b5b vcvtb.f16.f64 s11, d11
    \\3ffe01ee vcvtb.f32.f16 q7, q0
    \\b2ee6fca vcvtb.f32.f16 s24, s31
    \\b2ee6f5b vcvtb.f64.f16 d5, s31
    \\b7ff07a3 vcvtm.s16.f16 d10, d7
    \\f7ff4823 vcvtm.s16.f16 q9, q4
    \\bffee2e9 vcvtm.s32.f16 s28, s5
    \\f7ffa7a3 vcvtm.u16.f16 d26, d23
    \\f7ffe0e3 vcvtm.u16.f16 q15, q8
    \\bffe6979 vcvtm.u32.f16 s14, s19
    \\b7ff0941 vcvtn.s16.f16 d4, d9
    \\f7ff6041 vcvtn.s16.f16 q10, q8
    \\fdfeeb39 vcvtn.s32.f16 s7, s23
    \\b7ff8531 vcvtn.u16.f16 d3, d5
    \\f7ffe4c1 vcvtn.u16.f16 q14, q10
    \\fdfe4f79 vcvtn.u32.f16 s15, s30
    \\f7ff0c12 vcvtp.s16.f16 d17, d12
    \\f7ff6ae2 vcvtp.s16.f16 q15, q13
    \\fefee569 vcvtp.s32.f16 s13, s11
    \\b7ff86a2 vcvtp.u16.f16 d10, d6
    \\f7ffeae2 vcvtp.u16.f16 q15, q13
    \\befe6289 vcvtp.u32.f16 s16, s5
    \\fdee4939 vcvtr.s32.f16 s7, s18
    \\bcee6629 vcvtr.u32.f16 s4, s13
    \\b3eec059 vcvtt.bf16.f32 s10, s0
    \\3fee0d7e vcvtt.f16.f32 q3, q6
    \\b3eeecda vcvtt.f16.f32 s26, s25
    \\b3eecb8b vcvtt.f16.f64 s16, d11
    \\3ffe07de vcvtt.f32.f16 q6, q3
    \\b2eec90a vcvtt.f32.f16 s0, s18
    \\f2eecd8b vcvtt.f64.f16 d24, s26
    \\1beeee7f vddup.u16 q3, r10, #4
    \\27eeeedf vddup.u32 q6, r6, #4
    \\01eeee7f vddup.u8 q3, r0, #4
    \\8beeaa89 vdiv.f16 s16, s23, s21
    \\43fc20bd vdot.bf16 d27, d3, d16
    \\0efe23ad vdot.bf16 d10, d14, d3[1]
    \\0afc4aed vdot.bf16 q7, q5, q5
    \\44fe614d vdot.bf16 q10, q2, d1[1]
    \\13eee75f vdwdup.u16 q2, r2, r7, #8
    \\27ee619f vdwdup.u32 q4, r6, r1, #2
    \\03eee95f vdwdup.u8 q2, r2, r9, #8
    \\35fe4cee vfma.f16 q7, q2, r12
    \\aaeea3c9 vfma.f16 s24, s21, s7
    \\1bef16dc vfma.f16 d13, d11, d6
    \\18eff46c vfma.f16 q3, q12, q10
    \\3dee412e vfma.f32 q1, q6, r1
    \\78fc3608 vfmab.bf16 q8, q4, q11
    \\74fe39e8 vfmab.bf16 q15, q2, d1[3]
    \\6dfc1e98 vfmal.f16 d25, s26, s28
    \\49fe36e8 vfmal.f16 d30, s18, s13[0]
    \\20fcdf28 vfmal.f16 q1, d16, d15
    \\40fedee8 vfmal.f16 q15, d16, d6[1]
    \\3dfe4ade vfmas.f16 q6, q6, r10
    \\3bee4b7e vfmas.f32 q3, q5, r11
    \\72fcfc28 vfmat.bf16 q9, q9, q14
    \\34fe5108 vfmat.bf16 q0, q2, d1[0]
    \\efee4af9 vfms.f16 s31, s30, s20
    \\75efb8bc vfms.f16 d27, d21, d24
    \\3aef548c vfms.f16 q4, q5, q2
    \\effc9398 vfmsl.f16 d25, s31, s6
    \\12feb798 vfmsl.f16 d9, s5, s15[0]
    \\eefc5ea8 vfmsl.f16 q13, d14, d14
    \\5dfe5a08 vfmsl.f16 q8, d13, d2[1]
    \\daeeec19 vfnma.f16 s3, s21, s25
    \\93eeac69 vfnms.f16 s12, s7, s25
    \\12ee488f vhadd.s16 q4, q1, r8
    \\26ee4c0f vhadd.s32 q0, q3, r12
    \\0aee41cf vhadd.s8 q6, q5, r1
    \\1efe48af vhadd.u16 q5, q7, r8
    \\20fe440f vhadd.u32 q0, q0, r4
    \\0efe4c0f vhadd.u8 q0, q7, r12
    \\1eee02af vhcadd.s16 q5, q7, q1, #90
    \\10ee089f vhcadd.s16 q4, q0, q4, #270
    \\28ee04af vhcadd.s32 q5, q4, q2, #90
    \\24ee041f vhcadd.s32 q0, q2, q2, #270
    \\08ee040f vhcadd.s8 q0, q4, q2, #90
    \\06ee00df vhcadd.s8 q6, q3, q0, #270
    \\18ee423f vhsub.s16 q1, q4, r2
    \\2cee48bf vhsub.s32 q5, q6, r8
    \\0eee4a3f vhsub.s8 q1, q7, r10
    \\1afe467f vhsub.u16 q3, q5, r6
    \\24fe4c1f vhsub.u32 q0, q2, r12
    \\00fe405f vhsub.u8 q2, q0, r0
    \\15ee6eef vidup.u16 q7, r4, #1
    \\23eeee4f vidup.u32 q2, r2, #4
    \\03ee6f0f vidup.u8 q0, r2, #2
    \\b0fec6fa vins.f16 s30, s12
    \\15eee66f viwdup.u16 q3, r4, r7, #4
    \\2dee630f viwdup.u32 q0, r12, r3, #2
    \\05eee6af viwdup.u8 q5, r4, r7, #4
    \\f9eee79b vjcvt.s32.f64 s19, d23
    \\9bfc807e vld20.16 {q3, q4}, [r11]
    \\b5fc00df vld20.32 {q6, q7}, [r5]!
    \\b1fc00de vld20.8 {q6, q7}, [r1]!
    \\b8fca03e vld21.16 {q1, q2}, [r8]!
    \\bafc203f vld21.32 {q1, q2}, [r10]!
    \\90fc203e vld21.8 {q1, q2}, [r0]
    \\b1fc819e vld40.16 {q4, q5, q6, q7}, [r1]!
    \\9efc013f vld40.32 {q1, q2, q3, q4}, [lr]
    \\97fc019e vld40.8 {q4, q5, q6, q7}, [r7]
    \\b1fca19e vld41.16 {q4, q5, q6, q7}, [r1]!
    \\b3fc217f vld41.32 {q3, q4, q5, q6}, [r3]!
    \\b8fc215e vld41.8 {q2, q3, q4, q5}, [r8]!
    \\99fcc11e vld42.16 {q0, q1, q2, q3}, [r9]
    \\b7fc415f vld42.32 {q2, q3, q4, q5}, [r7]!
    \\95fc417e vld42.8 {q3, q4, q5, q6}, [r5]
    \\bafce15e vld43.16 {q2, q3, q4, q5}, [r10]!
    \\9efc615f vld43.32 {q2, q3, q4, q5}, [lr]
    \\bbfc617e vld43.8 {q3, q4, q5, q6}, [r11]!
    \\95ed7c79 vldr.16 s14, [r5, #248]
    \\3ced2b3e vldrb.8 q1, [r12, #-43]!
    \\9efc084e vldrb.8 q2, [lr, q4]
    \\16edd0ee vldrb.s16 q7, [r6, #-80]
    \\99ec86ce vldrb.s16 q6, [r9, q3]
    \\b5ec5f0f vldrb.s32 q0, [r5], #95
    \\90ec04af vldrb.s32 q5, [r0, q2]
    \\9ced4d1e vldrb.s8 q0, [r12, #77]
    \\92fc004e vldrb.s8 q2, [r2, q0]
    \\33fcee6e vldrb.u16 q3, [r3], #-110
    \\95fc86ce vldrb.u16 q6, [r5, q3]
    \\37fc042f vldrb.u32 q1, [r7], #-4
    \\91fc04ef vldrb.u32 q7, [r1, q2]
    \\16ed23fe vldrb.u8 q7, [r6, #-35]
    \\94fc06ae vldrb.u8 q5, [r4, q3]
    \\9efcdd8f vldrd.64 q4, [lr, q6, uxtw #3]
    \\1cfd381f vldrd.64 q0, [q6, #-448]
    \\9efcd38f vldrd.f64 q4, [lr, q1, uxtw #3]
    \\3cfd17bf vldrd.f64 q5, [q6, #-184]!
    \\98fcdc6f vldrd.s64 q3, [r8, q6]
    \\b0fd27bf vldrd.s64 q5, [q0, #312]!
    \\94fcd90f vldrd.u64 q0, [r4, q4, uxtw #3]
    \\1efd643f vldrd.u64 q1, [q7, #-800]
    \\31ecb3be vldrh.16 q5, [r1], #-102
    \\94fc9f4e vldrh.16 q2, [r4, q7, uxtw #1]
    \\18edf23e vldrh.f16 q1, [r8, #-228]
    \\9bfc930e vldrh.f16 q0, [r11, q1, uxtw #1]
    \\99eddf3e vldrh.s16 q1, [r9, #190]
    \\95fc9fae vldrh.s16 q5, [r5, q7, uxtw #1]
    \\9ced2e2f vldrh.s32 q1, [r4, #92]
    \\90ec19cf vldrh.s32 q6, [r0, q4, uxtw #1]
    \\bcece27e vldrh.u16 q3, [r12], #196
    \\97fc934e vldrh.u16 q2, [r7, q1, uxtw #1]
    \\3dfc74ef vldrh.u32 q7, [r5], #-232
    \\93fc126f vldrh.u32 q3, [r3, q1]
    \\9aed0a1f vldrw.32 q0, [r10, #40]
    \\93fc47af vldrw.32 q5, [r3, q3, uxtw #2]
    \\90fd5bfe vldrw.32 q7, [q0, #364]
    \\90ed3fdf vldrw.f32 q6, [r0, #252]
    \\94fc48ef vldrw.f32 q7, [r4, q4]
    \\36fd235e vldrw.f32 q2, [q3, #-140]!
    \\95ed63bf vldrw.s32 q5, [r5, #396]
    \\97fc4c2f vldrw.s32 q1, [r7, q6]
    \\32fd5bfe vldrw.s32 q7, [q1, #-364]!
    \\17ed7dff vldrw.u32 q7, [r7, #-500]
    \\91fc41af vldrw.u32 q5, [r1, q0, uxtw #2]
    \\34fd021e vldrw.u32 q0, [q2, #-8]!
    \\38ec000a vlldm r8
    \\29ec000a vlstm r9
    \\59ef0f5f vmax.f16 d21, d9, d15
    \\16efc00f vmax.f16 q0, q11, q0
    \\37ee892e vmaxa.s16 q1, q4
    \\3bee8b2e vmaxa.s32 q1, q5
    \\33ee81ae vmaxa.s8 q5, q0
    \\e4ee0eef vmaxav.s16 lr, q7
    \\e8ee0c9f vmaxav.s32 r9, q6
    \\e0ee027f vmaxav.s8 r7, q1
    \\87fea029 vmaxnm.f16 s4, s15, s1
    \\18ff140f vmaxnm.f16 d0, d8, d4
    \\58fffa2f vmaxnm.f16 q9, q12, q13
    \\3ffe834e vmaxnma.f16 q2, q1
    \\3fee836e vmaxnma.f32 q3, q1
    \\ecfe0e7f vmaxnmav.f16 r7, q7
    \\ecee06bf vmaxnmav.f32 r11, q3
    \\eefe027f vmaxnmv.f16 r7, q1
    \\eeee021f vmaxnmv.f32 r1, q1
    \\e6ee0c7f vmaxv.s16 r7, q6
    \\eaee00cf vmaxv.s32 r12, q0
    \\e2ee0a7f vmaxv.s8 r7, q5
    \\e6fe044f vmaxv.u16 r4, q2
    \\eafe0e2f vmaxv.u32 r2, q7
    \\e2fe007f vmaxv.u8 r7, q0
    \\36ef079f vmin.f16 d9, d6, d7
    \\3eefc24f vmin.f16 q2, q15, q1
    \\37ee835e vmina.s16 q2, q1
    \\3bee857e vmina.s32 q3, q2
    \\33ee893e vmina.s8 q1, q4
    \\e4ee8e9f vminav.s16 r9, q7
    \\e8ee867f vminav.s32 r7, q3
    \\e0ee802f vminav.s8 r2, q0
    \\c9fe6fd9 vminnm.f16 s27, s18, s31
    \\7dff9def vminnm.f16 d30, d29, d13
    \\74fffeef vminnm.f16 q15, q10, q15
    \\3ffe83be vminnma.f16 q5, q1
    \\3fee89be vminnma.f32 q5, q4
    \\ecfe8c5f vminnmav.f16 r5, q6
    \\ecee829f vminnmav.f32 r9, q1
    \\eefe8c2f vminnmv.f16 r2, q6
    \\eeee887f vminnmv.f32 r7, q4
    \\e6ee8aef vminv.s16 lr, q5
    \\eaee840f vminv.s32 r0, q2
    \\e2ee842f vminv.s8 r2, q2
    \\e6fe80cf vminv.u16 r12, q0
    \\eafe84cf vminv.u32 r12, q2
    \\e2fe8e2f vminv.u8 r2, q7
    \\0dee8db9 vmla.f16 s22, s27, s26
    \\1def93bd vmla.f16 d11, d29, d3
    \\99efe551 vmla.f16 d5, d25, d5[2]
    \\1cef7c0d vmla.f16 q0, q6, q14
    \\d0ffc901 vmla.f16 q8, q8, d1[1]
    \\1bee414e vmla.i16 q2, q5, r1
    \\2fee414e vmla.i32 q2, q7, r1
    \\01ee44ee vmla.i8 q7, q0, r4
    \\19ee422e vmla.s16 q1, q4, r2
    \\2fee470e vmla.s32 q0, q7, r7
    \\0fee452e vmla.s8 q1, q7, r5
    \\1dee466e vmla.u16 q3, q6, r6
    \\2dee48ae vmla.u32 q5, q6, r8
    \\01ee420e vmla.u8 q0, q0, r2
    \\f0ee008e vmladav.s16 r8, q0, q0
    \\f9ee0e6e vmladav.s32 r6, q4, q7
    \\f4ee0c8f vmladav.s8 r8, q2, q6
    \\f4fe00ce vmladav.u16 r12, q2, q0
    \\f5fe0e6e vmladav.u32 r6, q2, q7
    \\f4fe0acf vmladav.u8 r12, q2, q5
    \\feee2a8e vmladava.s16 r8, q7, q5
    \\f3ee24ce vmladava.s32 r12, q1, q2
    \\feee2caf vmladava.s8 r10, q7, q6
    \\f2fe20ae vmladava.u16 r10, q1, q0
    \\f3fe26ce vmladava.u32 r12, q1, q3
    \\f2fe2a4f vmladava.u8 r4, q1, q5
    \\f0ee283e vmladavax.s16 r2, q0, q4
    \\fdee22de vmladavax.s32 r12, q6, q1
    \\f2ee24df vmladavax.s8 r12, q1, q2
    \\faee043e vmladavx.s16 r2, q5, q2
    \\fbee023e vmladavx.s32 r2, q5, q1
    \\f2ee049f vmladavx.s8 r8, q1, q2
    \\caee00ae vmlaldav.s16 r10, r9, q5, q0
    \\c5ee00ce vmlaldav.s32 r12, r9, q2, q0
    \\8afe0aae vmlaldav.u16 r10, r1, q5, q5
    \\d3fe0cae vmlaldav.u32 r10, r11, q1, q6
    \\c8ee206e vmlaldava.s16 r6, r9, q4, q0
    \\a1ee262e vmlaldava.s32 r2, r5, q0, q3
    \\d2fe24ae vmlaldava.u16 r10, r11, q1, q2
    \\adfe262e vmlaldava.u32 r2, r5, q6, q3
    \\9aee267e vmlaldavax.s16 r6, r3, q5, q3
    \\bfee28de vmlaldavax.s32 r12, r7, q7, q4
    \\a4ee0c7e vmlaldavx.s16 r6, r5, q2, q6
    \\9bee029e vmlaldavx.s32 r8, r3, q5, q1
    \\aeee0c4e vmlalv.s16 r4, r5, q7, q6
    \\bbee048e vmlalv.s32 r8, r7, q5, q2
    \\c6fe022e vmlalv.u16 r2, r9, q3, q1
    \\93fe0e4e vmlalv.u32 r4, r3, q1, q7
    \\d6ee266e vmlalva.s16 r6, r11, q3, q3
    \\b3ee222e vmlalva.s32 r2, r7, q1, q1
    \\9efe240e vmlalva.u16 r0, r3, q7, q2
    \\d7fe2c2e vmlalva.u32 r2, r11, q3, q6
    \\17ee4ade vmlas.i16 q6, q3, r10
    \\21ee47de vmlas.i32 q6, q0, r7
    \\0bee483e vmlas.i8 q1, q5, r8
    \\17ee499e vmlas.s16 q4, q3, r9
    \\2fee435e vmlas.s32 q2, q7, r3
    \\0bee453e vmlas.s8 q1, q5, r5
    \\1dee42fe vmlas.u16 q7, q6, r2
    \\27ee481e vmlas.u32 q0, q3, r8
    \\0fee4e5e vmlas.u8 q2, q7, lr
    \\f8ee02ce vmlav.s16 r12, q4, q1
    \\fbee06ce vmlav.s32 r12, q5, q3
    \\f0ee066f vmlav.s8 r6, q0, q3
    \\f8fe08ae vmlav.u16 r10, q4, q4
    \\f1fe0ece vmlav.u32 r12, q0, q7
    \\f0fe046f vmlav.u8 r6, q0, q2
    \\f2ee2e0e vmlava.s16 r0, q1, q7
    \\f1ee2cce vmlava.s32 r12, q0, q6
    \\faee2c2f vmlava.s8 r2, q5, q6
    \\f0fe2a4e vmlava.u16 r4, q0, q5
    \\f5fe24ae vmlava.u32 r10, q2, q2
    \\f2fe2e2f vmlava.u8 r2, q1, q7
    \\0ceeeae9 vmls.f16 s28, s25, s21
    \\37ef1a2d vmls.f16 d2, d7, d10
    \\dcef6755 vmls.f16 d21, d12, d7[2]
    \\3eefda4d vmls.f16 q2, q15, q5
    \\d6ff6525 vmls.f16 q9, q3, d5[2]
    \\fcee098e vmlsdav.s16 r8, q6, q4
    \\f9ee092e vmlsdav.s32 r2, q4, q4
    \\fefe03ce vmlsdav.s8 r12, q7, q1
    \\f4ee25ce vmlsdava.s16 r12, q2, q2
    \\f9ee252e vmlsdava.s32 r2, q4, q2
    \\f2fe2f0e vmlsdava.s8 r0, q1, q7
    \\f8ee27be vmlsdavax.s16 r10, q4, q3
    \\f3ee2fbe vmlsdavax.s32 r10, q1, q7
    \\f6fe299e vmlsdavax.s8 r8, q3, q4
    \\f6ee033e vmlsdavx.s16 r2, q3, q1
    \\fbee051e vmlsdavx.s32 r0, q5, q2
    \\f8fe0dbe vmlsdavx.s8 r10, q4, q6
    \\96ee056e vmlsldav.s16 r6, r3, q3, q2
    \\c3ee0fae vmlsldav.s32 r10, r9, q1, q7
    \\c6ee2d2e vmlsldava.s16 r2, r9, q3, q6
    \\b5ee2b8e vmlsldava.s32 r8, r7, q2, q5
    \\8aee239e vmlsldavax.s16 r8, r1, q5, q1
    \\c7ee259e vmlsldavax.s32 r8, r9, q3, q2
    \\deee09de vmlsldavx.s16 r12, r11, q7, q4
    \\adee0b1e vmlsldavx.s32 r0, r5, q6, q5
    \\00fc642c vmmla.bf16 q1, q0, q10
    \\0eec04cf vmov r4, lr, q6[2], q6[0]
    \\14ec1a8f vmov q4[3], q4[1], r10, r4
    \\b7ee0049 vmov.f16 s8, #1.0
    \\0fee1039 vmov.f16 s30, r3
    \\12ee90c9 vmov.f16 r12, s5
    \\b0ee42cf vmovlb.s16 q6, q1
    \\a8ee46cf vmovlb.s8 q6, q3
    \\b0fe42ef vmovlb.u16 q7, q1
    \\a8fe480f vmovlb.u8 q0, q4
    \\b0ee483f vmovlt.s16 q1, q4
    \\a8ee4a3f vmovlt.s8 q1, q5
    \\b0fe4abf vmovlt.u16 q5, q5
    \\a8fe40bf vmovlt.u8 q5, q0
    \\31fe830e vmovnb.i16 q0, q1
    \\35fe898e vmovnb.i32 q4, q4
    \\31fe833e vmovnt.i16 q1, q1
    \\35fe89fe vmovnt.i32 q7, q4
    \\f0fe666a vmovx.f16 s13, s13
    \\31fe670e vmul.f16 q0, q0, r7
    \\2cee8979 vmul.f16 s14, s25, s18
    \\52ff1c1d vmul.f16 d17, d2, d12
    \\91efc489 vmul.f16 d8, d17, d4[0]
    \\5afffa2d vmul.f16 q9, q13, q13
    \\94ffef49 vmul.f16 q2, q10, d7[3]
    \\3dee6bee vmul.f32 q7, q6, r11
    \\11ee635e vmul.i16 q2, q0, r3
    \\23ee617e vmul.i32 q3, q1, r1
    \\07ee673e vmul.i8 q1, q3, r7
    \\15ee629e vmul.s16 q4, q2, r2
    \\2dee67be vmul.s32 q5, q6, r7
    \\09ee61be vmul.s8 q5, q4, r1
    \\1fee659e vmul.u16 q4, q7, r5
    \\2dee63fe vmul.u32 q7, q6, r3
    \\05ee683e vmul.u8 q1, q2, r8
    \\13ee01ee vmulh.s16 q7, q1, q0
    \\27ee01ce vmulh.s32 q6, q3, q0
    \\01ee0fce vmulh.s8 q6, q0, q7
    \\13fe05ce vmulh.u16 q6, q1, q2
    \\23fe038e vmulh.u32 q4, q1, q1
    \\0dfe038e vmulh.u8 q4, q6, q1
    \\35fe08ee vmullb.p16 q7, q2, q4
    \\33ee0e4e vmullb.p8 q2, q1, q7
    \\13ee0e0e vmullb.s16 q0, q1, q7
    \\27ee020e vmullb.s32 q0, q3, q1
    \\01ee0e2e vmullb.s8 q1, q0, q7
    \\11fe0c0e vmullb.u16 q0, q0, q6
    \\2dfe068e vmullb.u32 q4, q6, q3
    \\0bfe02ae vmullb.u8 q5, q5, q1
    \\3dfe049e vmullt.p16 q4, q6, q2
    \\3fee0cde vmullt.p8 q6, q7, q6
    \\15ee041e vmullt.s16 q0, q2, q2
    \\29ee083e vmullt.s32 q1, q4, q4
    \\0fee0e7e vmullt.s8 q3, q7, q7
    \\13fe045e vmullt.u16 q2, q1, q2
    \\2dfe025e vmullt.u32 q2, q6, q1
    \\01fe06fe vmullt.u8 q7, q0, q3
    \\f1ee6639 vneg.f16 s7, s13
    \\f5ff8d27 vneg.f16 d18, d13
    \\b5ffc2e7 vneg.f16 q7, q1
    \\51eecce9 vnmla.f16 s29, s3, s24
    \\1eeeab49 vnmls.f16 s8, s29, s23
    \\2beec139 vnmul.f16 s6, s23, s2
    \\1fff8e7d vpadd.f16 d7, d31, d14
    \\16ff22ff vpmax.f16 d15, d6, d18
    \\77ff27cf vpmin.f16 d28, d7, d23
    \\31fe4d0f vpnot 
    \\3dfe07ef vpsel q7, q6, q3
    \\14ee616f vqadd.s16 q3, q2, r1
    \\26ee69ef vqadd.s32 q7, q3, r9
    \\0eee656f vqadd.s8 q3, q7, r5
    \\1cfe684f vqadd.u16 q2, q6, r8
    \\26fe626f vqadd.u32 q3, q3, r2
    \\0cfe6e6f vqadd.u8 q3, q6, lr
    \\1aee000e vqdmladh.s16 q0, q5, q0
    \\26ee0a6e vqdmladh.s32 q3, q3, q5
    \\00ee0e2e vqdmladh.s8 q1, q0, q7
    \\1eee0a7e vqdmladhx.s16 q3, q7, q5
    \\2cee0e5e vqdmladhx.s32 q2, q6, q7
    \\02ee0e1e vqdmladhx.s8 q0, q1, q7
    \\1cee688e vqdmlah.s16 q4, q6, r8
    \\28ee6a0e vqdmlah.s32 q0, q4, r10
    \\0cee69ae vqdmlah.s8 q5, q6, r9
    \\1eee615e vqdmlash.s16 q2, q7, r1
    \\2eee6b9e vqdmlash.s32 q4, q7, r11
    \\02ee687e vqdmlash.s8 q3, q1, r8
    \\1efe0aee vqdmlsdh.s16 q7, q7, q5
    \\2afe02ae vqdmlsdh.s32 q5, q5, q1
    \\02fe04ae vqdmlsdh.s8 q5, q1, q2
    \\1efe0a5e vqdmlsdhx.s16 q2, q7, q5
    \\2efe08be vqdmlsdhx.s32 q5, q7, q4
    \\04fe0efe vqdmlsdhx.s8 q7, q2, q7
    \\15ee670e vqdmulh.s16 q0, q2, r7
    \\2dee6a6e vqdmulh.s32 q3, q6, r10
    \\09ee69ce vqdmulh.s8 q6, q4, r9
    \\32ee01ef vqdmullb.s16 q7, q1, q0
    \\32ee6b2f vqdmullb.s16 q1, q1, r11
    \\32fe0b6f vqdmullb.s32 q3, q1, q5
    \\30fe69ef vqdmullb.s32 q7, q0, r9
    \\34ee0bff vqdmullt.s16 q7, q2, q5
    \\3cee611f vqdmullt.s16 q0, q6, r1
    \\3afe0b3f vqdmullt.s32 q1, q5, q5
    \\32fe667f vqdmullt.s32 q3, q1, r6
    \\33ee0b0e vqmovnb.s16 q0, q5
    \\37ee01ee vqmovnb.s32 q7, q0
    \\33fe098e vqmovnb.u16 q4, q4
    \\37fe054e vqmovnb.u32 q2, q2
    \\33ee0b7e vqmovnt.s16 q3, q5
    \\37ee0b3e vqmovnt.s32 q1, q5
    \\33fe039e vqmovnt.u16 q4, q1
    \\37fe017e vqmovnt.u32 q3, q0
    \\31ee852e vqmovunb.s16 q1, q2
    \\35ee876e vqmovunb.s32 q3, q3
    \\31ee877e vqmovunt.s16 q3, q3
    \\35ee855e vqmovunt.s32 q2, q2
    \\1eee032e vqrdmladh.s16 q1, q7, q1
    \\2eee074e vqrdmladh.s32 q2, q7, q3
    \\08ee0b4e vqrdmladh.s8 q2, q4, q5
    \\18ee0b3e vqrdmladhx.s16 q1, q4, q5
    \\28ee09de vqrdmladhx.s32 q6, q4, q4
    \\0aee0b1e vqrdmladhx.s8 q0, q5, q5
    \\1cee416e vqrdmlah.s16 q3, q6, r1
    \\19ff336b vqrdmlah.s16 d6, d9, d19
    \\deef6f8e vqrdmlah.s16 d24, d14, d7[3]
    \\54ff7eeb vqrdmlah.s16 q15, q2, q15
    \\dcff6ece vqrdmlah.s16 q14, q6, d6[3]
    \\20ee4ace vqrdmlah.s32 q6, q0, r10
    \\67ff366b vqrdmlah.s32 d22, d7, d22
    \\e5ef620e vqrdmlah.s32 d16, d5, d2[1]
    \\28fffecb vqrdmlah.s32 q6, q12, q15
    \\e8ffe82e vqrdmlah.s32 q9, q12, d8[1]
    \\02ee4b4e vqrdmlah.s8 q2, q1, r11
    \\10ee447e vqrdmlash.s16 q3, q0, r4
    \\20ee461e vqrdmlash.s32 q0, q0, r6
    \\00ee41fe vqrdmlash.s8 q7, q0, r1
    \\1afe010e vqrdmlsdh.s16 q0, q5, q0
    \\22fe0f0e vqrdmlsdh.s32 q0, q1, q7
    \\00fe0dee vqrdmlsdh.s8 q7, q0, q6
    \\14fe031e vqrdmlsdhx.s16 q0, q2, q1
    \\28fe07be vqrdmlsdhx.s32 q5, q4, q3
    \\06fe037e vqrdmlsdhx.s8 q3, q3, q1
    \\16ff9a5c vqrdmlsh.s16 d5, d22, d10
    \\94efed1f vqrdmlsh.s16 d1, d20, d5[3]
    \\5cff70cc vqrdmlsh.s16 q14, q6, q8
    \\d0ffc80f vqrdmlsh.s16 q8, q8, d0[1]
    \\6dff3dac vqrdmlsh.s32 d26, d13, d29
    \\e1ef46bf vqrdmlsh.s32 d27, d1, d6[0]
    \\2afffa4c vqrdmlsh.s32 q2, q13, q13
    \\e8ffcecf vqrdmlsh.s32 q14, q12, d14[0]
    \\19fe682e vqrdmulh.s16 q1, q4, r8
    \\29fe61ee vqrdmulh.s32 q7, q4, r1
    \\0bfe650e vqrdmulh.s8 q0, q5, r5
    \\37eee09e vqrshl.s16 q4, r0
    \\3beee9fe vqrshl.s32 q7, r9
    \\33eeeafe vqrshl.s8 q7, r10
    \\37fee17e vqrshl.u16 q3, r1
    \\3bfeec7e vqrshl.u32 q3, r12
    \\33fee47e vqrshl.u8 q3, r4
    \\89ee452f vqrshrnb.s16 q1, q2, #7
    \\90ee470f vqrshrnb.s32 q0, q3, #16
    \\8efe476f vqrshrnb.u16 q3, q3, #2
    \\9efe434f vqrshrnb.u32 q2, q1, #2
    \\89ee4dbf vqrshrnt.s16 q5, q6, #7
    \\96ee415f vqrshrnt.s32 q2, q0, #10
    \\8bfe47bf vqrshrnt.u16 q5, q3, #5
    \\9ffe453f vqrshrnt.u32 q1, q2, #1
    \\8ffecc0f vqrshrunb.s16 q0, q6, #1
    \\99fecaef vqrshrunb.s32 q7, q5, #7
    \\88fece3f vqrshrunt.s16 q1, q7, #8
    \\93fec87f vqrshrunt.s32 q3, q4, #13
    \\35eee03e vqshl.s16 q1, r0
    \\39eee7fe vqshl.s32 q7, r7
    \\31eeec5e vqshl.s8 q2, r12
    \\35feee9e vqshl.u16 q4, lr
    \\39feeafe vqshl.u32 q7, r10
    \\31fee57e vqshl.u8 q3, r5
    \\8bee4eaf vqshrnb.s16 q5, q7, #5
    \\9fee48af vqshrnb.s32 q5, q4, #1
    \\8cfe442f vqshrnb.u16 q1, q2, #4
    \\98fe48af vqshrnb.u32 q5, q4, #8
    \\8dee44bf vqshrnt.s16 q5, q2, #3
    \\94ee4cff vqshrnt.s32 q7, q6, #12
    \\89fe407f vqshrnt.u16 q3, q0, #7
    \\93fe4cdf vqshrnt.u32 q6, q6, #13
    \\88eeca2f vqshrunb.s16 q1, q5, #8
    \\95eec26f vqshrunb.s32 q3, q1, #11
    \\8aeec01f vqshrunt.s16 q0, q0, #6
    \\93eecabf vqshrunt.s32 q5, q5, #13
    \\1aee6bdf vqsub.s16 q6, q5, r11
    \\20ee613f vqsub.s32 q1, q0, r1
    \\06ee611f vqsub.s8 q0, q3, r1
    \\18fe6a1f vqsub.u16 q0, q4, r10
    \\2afe66bf vqsub.u32 q5, q5, r6
    \\0cfe6b7f vqsub.u8 q3, q6, r11
    \\b7ff01f5 vrecpe.f16 d15, d1
    \\f7ff6085 vrecpe.f16 q12, q8
    \\19ef364f vrecps.f16 d4, d9, d22
    \\1eeffc0f vrecps.f16 q0, q15, q14
    \\b8fe66e9 vrinta.f16 s28, s13
    \\f6ff0e95 vrinta.f16 d25, d14
    \\b6ff4c25 vrinta.f16 q1, q6
    \\bbfe4f69 vrintm.f16 s12, s30
    \\b6ffa6c6 vrintm.f16 d12, d22
    \\f6ffccc6 vrintm.f16 q14, q6
    \\b9fe4109 vrintn.f16 s0, s2
    \\f6ff22b4 vrintn.f16 d27, d18
    \\f6ff4a04 vrintn.f16 q8, q5
    \\bafe6cb9 vrintp.f16 s22, s25
    \\f6ffabb7 vrintp.f16 d27, d27
    \\f6ffe0e7 vrintp.f16 q15, q8
    \\b6ee6e79 vrintr.f16 s14, s29
    \\f6ee6dba vrintr.f32 s23, s27
    \\f6ee482b vrintr.f64 d18, d8
    \\b7ee40a9 vrintx.f16 s20, s0
    \\b6ff8014 vrintx.f16 d1, d0
    \\b6ffeea4 vrintx.f16 q5, q15
    \\b6eee8d9 vrintz.f16 s26, s17
    \\b6ffaed5 vrintz.f16 d13, d30
    \\b6ffc4e5 vrintz.f16 q7, q2
    \\d8ee026f vrmlaldavh.s32 r6, r11, q4, q1
    \\b4fe006f vrmlaldavh.u32 r6, r7, q2, q0
    \\86ee260f vrmlaldavha.s32 r0, r1, q3, q3
    \\b0fe2caf vrmlaldavha.u32 r10, r7, q0, q6
    \\d2ee243f vrmlaldavhax.s32 r2, r11, q1, q2
    \\8aee023f vrmlaldavhx.s32 r2, r1, q5, q1
    \\c6ee0e6f vrmlalvh.s32 r6, r9, q3, q7
    \\88fe042f vrmlalvh.u32 r2, r1, q4, q2
    \\a0ee2e6f vrmlalvha.s32 r6, r5, q0, q7
    \\98fe224f vrmlalvha.u32 r4, r3, q4, q1
    \\9cfe098e vrmlsldavh.s32 r8, r3, q6, q4
    \\a6fe2d6e vrmlsldavha.s32 r6, r5, q3, q6
    \\cafe2f1e vrmlsldavhax.s32 r0, r9, q5, q7
    \\92fe0f3e vrmlsldavhx.s32 r2, r3, q1, q7
    \\1dee097e vrmulh.s16 q3, q6, q4
    \\27ee057e vrmulh.s32 q3, q3, q2
    \\03ee0b1e vrmulh.s8 q0, q1, q5
    \\19fe07be vrmulh.u16 q5, q4, q3
    \\2ffe0d1e vrmulh.u32 q0, q7, q6
    \\05fe07fe vrmulh.u8 q7, q2, q3
    \\37ee627e vrshl.s16 q3, r2
    \\3bee623e vrshl.s32 q1, r2
    \\33ee6e5e vrshl.s8 q2, lr
    \\37fe60be vrshl.u16 q5, r0
    \\3bfe60de vrshl.u32 q6, r0
    \\33fe685e vrshl.u8 q2, r8
    \\89fecf6f vrshrnb.i16 q3, q7, #7
    \\9ffec50f vrshrnb.i32 q0, q2, #1
    \\88fec79f vrshrnt.i16 q4, q3, #8
    \\93fecbff vrshrnt.i32 q7, q5, #13
    \\f7ffa0f5 vrsqrte.f16 d31, d16
    \\b7ffe625 vrsqrte.f16 q1, q11
    \\32ef321f vrsqrts.f16 d1, d2, d18
    \\70ef52af vrsqrts.f16 q13, q0, q1
    \\34fe0e0f vsbc.i32 q0, q2, q7
    \\38fe063f vsbci.i32 q1, q4, q3
    \\9fec080b vscclrm {d0-d3, vpr}
    \\68fc044d vsdot.s8 d20, d8, d4
    \\21fe84dd vsdot.s8 d13, d17, d4[0]
    \\20fc46ad vsdot.s8 q5, q0, q3
    \\62fee64d vsdot.s8 q10, q9, d6[1]
    \\02fe0089 vseleq.f16 s16, s4, s0
    \\41fe832a vseleq.f32 s5, s3, s6
    \\05fea8db vseleq.f64 d13, d21, d24
    \\2bfeaef9 vselge.f16 s30, s23, s29
    \\6bfe0eea vselge.f32 s29, s22, s28
    \\21feac9b vselge.f64 d9, d17, d28
    \\77fe00f9 vselgt.f16 s31, s14, s0
    \\7efea44a vselgt.f32 s9, s29, s9
    \\3cfe23db vselgt.f64 d13, d12, d19
    \\50fe84e9 vselvs.f16 s29, s1, s8
    \\1efe017a vselvs.f32 s14, s28, s2
    \\1bfea1eb vselvs.f64 d14, d27, d17
    \\35ee6bbe vshl.s16 q5, r11
    \\39ee65be vshl.s32 q5, r5
    \\31ee6cde vshl.s8 q6, r12
    \\35fe637e vshl.u16 q3, r3
    \\39fe65be vshl.u32 q5, r5
    \\31fe667e vshl.u8 q3, r6
    \\a8eec04f vshlc q2, r0, #8
    \\35ee0d6e vshllb.s16 q3, q6, #16
    \\b9ee480f vshllb.s16 q0, q4, #9
    \\31ee098e vshllb.s8 q4, q4, #8
    \\aeee4ccf vshllb.s8 q6, q6, #6
    \\35fe0f8e vshllb.u16 q4, q7, #16
    \\b4fe4a2f vshllb.u16 q1, q5, #4
    \\31fe0b6e vshllb.u8 q3, q5, #8
    \\acfe424f vshllb.u8 q2, q1, #4
    \\35ee09be vshllt.s16 q5, q4, #16
    \\b6ee467f vshllt.s16 q3, q3, #6
    \\31ee0dde vshllt.s8 q6, q6, #8
    \\aeee4c5f vshllt.s8 q2, q6, #6
    \\35fe055e vshllt.u16 q2, q2, #16
    \\b1fe4a5f vshllt.u16 q2, q5, #1
    \\31fe0d9e vshllt.u8 q4, q6, #8
    \\adfe42df vshllt.u8 q6, q1, #5
    \\8eeecdcf vshrnb.i16 q6, q6, #2
    \\90eec78f vshrnb.i32 q4, q3, #16
    \\8feecb9f vshrnt.i16 q4, q5, #1
    \\9deec75f vshrnt.i32 q2, q3, #3
    \\6efc60cc vsmmla.s8 q14, q7, q8
    \\f1eec099 vsqrt.f16 s19, s0
    \\86fc805e vst20.16 {q2, q3}, [r6]
    \\86fc009f vst20.32 {q4, q5}, [r6]
    \\89fc00de vst20.8 {q6, q7}, [r9]
    \\87fca0be vst21.16 {q5, q6}, [r7]
    \\81fc203f vst21.32 {q1, q2}, [r1]
    \\84fc207e vst21.8 {q3, q4}, [r4]
    \\85fc819e vst40.16 {q4, q5, q6, q7}, [r5]
    \\81fc011f vst40.32 {q0, q1, q2, q3}, [r1]
    \\a3fc013e vst40.8 {q1, q2, q3, q4}, [r3]!
    \\83fca17e vst41.16 {q3, q4, q5, q6}, [r3]
    \\a4fc215f vst41.32 {q2, q3, q4, q5}, [r4]!
    \\a3fc211e vst41.8 {q0, q1, q2, q3}, [r3]!
    \\a3fcc11e vst42.16 {q0, q1, q2, q3}, [r3]!
    \\a4fc411f vst42.32 {q0, q1, q2, q3}, [r4]!
    \\8afc415e vst42.8 {q2, q3, q4, q5}, [r10]
    \\a4fce17e vst43.16 {q3, q4, q5, q6}, [r4]!
    \\a2fc611f vst43.32 {q0, q1, q2, q3}, [r2]!
    \\acfc615e vst43.8 {q2, q3, q4, q5}, [r12]!
    \\c9edf8a9 vstr.16 s21, [r9, #496]
    \\a1ecb2ce vstrb.16 q6, [r1], #50
    \\8cec8e0e vstrb.16 q0, [r12, q7]
    \\a6ec446f vstrb.32 q3, [r6], #68
    \\84ec04cf vstrb.32 q6, [r4, q2]
    \\2eec1b9e vstrb.8 q4, [lr], #-27
    \\83ec0eae vstrb.8 q5, [r3, q7]
    \\07ed8e0e vstrb.i16 q0, [r7, #-14]
    \\8aec826e vstrb.i16 q3, [r10, q1]
    \\a4ec1f4f vstrb.i32 q2, [r4], #31
    \\82ec020f vstrb.i32 q0, [r2, q1]
    \\07ed659e vstrb.i8 q4, [r7, #-101]
    \\87ec0aae vstrb.i8 q5, [r7, q5]
    \\03ed9aae vstrb.s16 q5, [r3, #-26]
    \\8aec8cae vstrb.s16 q5, [r10, q6]
    \\01ed02ef vstrb.s32 q7, [r1, #-2]
    \\88ec0cef vstrb.s32 q7, [r8, q6]
    \\2aed7f9e vstrb.s8 q4, [r10, #-127]!
    \\8bec0c6e vstrb.s8 q3, [r11, q6]
    \\a4ed8e4e vstrb.u16 q2, [r4, #14]!
    \\8eec8eae vstrb.u16 q5, [lr, q7]
    \\a6ec01ef vstrb.u32 q7, [r6], #1
    \\88ec06af vstrb.u32 q5, [r8, q3]
    \\a7ed737e vstrb.u8 q3, [r7, #115]!
    \\8bec028e vstrb.u8 q4, [r11, q1]
    \\85ecd30f vstrd.64 q0, [r5, q1, uxtw #3]
    \\2cfd05bf vstrd.64 q5, [q6, #-40]!
    \\8eecd1af vstrd.f64 q5, [lr, q0, uxtw #3]
    \\82fd1c7f vstrd.f64 q3, [q1, #224]
    \\84ecd20f vstrd.i64 q0, [r4, q1]
    \\2cfd5a3f vstrd.i64 q1, [q6, #-720]!
    \\86ecd06f vstrd.s64 q3, [r6, q0]
    \\a2fd5f3f vstrd.s64 q1, [q1, #760]!
    \\88ecd02f vstrd.u64 q1, [r8, q0]
    \\00fd3d1f vstrd.u64 q0, [q0, #-488]
    \\0ceddc9e vstrh.16 q4, [r12, #-184]
    \\87ec9cae vstrh.16 q5, [r7, q6]
    \\2fed246f vstrh.32 q3, [r7, #-72]!
    \\8bec1c6f vstrh.32 q3, [r11, q6]
    \\87ed963e vstrh.f16 q1, [r7, #44]
    \\8bec980e vstrh.f16 q0, [r11, q4]
    \\24edaf5e vstrh.i16 q2, [r4, #-94]!
    \\83ec9c8e vstrh.i16 q4, [r3, q6]
    \\28ed1e2f vstrh.i32 q1, [r0, #-60]!
    \\84ec1ccf vstrh.i32 q6, [r4, q6]
    \\03edb89e vstrh.s16 q4, [r3, #-112]
    \\8aec964e vstrh.s16 q2, [r10, q3]
    \\abec176f vstrh.s32 q3, [r3], #46
    \\8aec198f vstrh.s32 q4, [r10, q4, uxtw #1]
    \\aaedcd9e vstrh.u16 q4, [r10, #154]!
    \\88ec91ae vstrh.u16 q5, [r8, q0, uxtw #1]
    \\8eed4a6f vstrh.u32 q3, [r6, #148]
    \\8cec1f6f vstrh.u32 q3, [r12, q7, uxtw #1]
    \\acec3e1f vstrw.32 q0, [r12], #248
    \\80ec4baf vstrw.32 q5, [r0, q5, uxtw #2]
    \\2efd4b3e vstrw.32 q1, [q7, #-300]!
    \\8eed12bf vstrw.f32 q5, [lr, #72]
    \\86ec484f vstrw.f32 q2, [r6, q4]
    \\04fd0cfe vstrw.f32 q7, [q2, #-48]
    \\27ed169f vstrw.i32 q4, [r7, #-88]!
    \\82ec4d4f vstrw.i32 q2, [r2, q6, uxtw #2]
    \\8cfd325e vstrw.i32 q2, [q6, #200]
    \\a7ed4e9f vstrw.s32 q4, [r7, #312]!
    \\8bec404f vstrw.s32 q2, [r11, q0]
    \\8efd50be vstrw.s32 q5, [q7, #320]
    \\2bec52df vstrw.u32 q6, [r11], #-328
    \\86ec458f vstrw.u32 q4, [r6, q2, uxtw #2]
    \\a6fd7f7e vstrw.u32 q3, [q3, #508]!
    \\3efe485f vsub.f16 q2, q7, r8
    \\7cee63e9 vsub.f16 s29, s24, s7
    \\78ef882d vsub.f16 d18, d24, d8
    \\3aefe20d vsub.f16 q0, q13, q9
    \\36ee4eff vsub.f32 q7, q3, lr
    \\1dee44ff vsub.i16 q7, q6, r4
    \\2bee431f vsub.i32 q0, q5, r3
    \\0dee489f vsub.i8 q4, q6, r8
    \\17ee45df vsub.s16 q6, q3, r5
    \\23ee4a3f vsub.s32 q1, q1, r10
    \\01ee41df vsub.s8 q6, q0, r1
    \\13ee421f vsub.u16 q0, q1, r2
    \\25ee407f vsub.u32 q3, q2, r0
    \\0bee401f vsub.u8 q0, q5, r0
    \\ccfe147d vsudot.u8 d23, d12, d4[0]
    \\c8fefced vsudot.u8 q15, q12, d12[1]
    \\24fc388d vudot.u8 d8, d4, d24
    \\2cfe938d vudot.u8 d8, d28, d3[0]
    \\28fc74ed vudot.u8 q7, q4, q10
    \\6afef4ad vudot.u8 q13, q13, d4[1]
    \\62fcda0c vummla.u8 q8, q9, q5
    \\a7fc868d vusdot.s8 d8, d23, d6
    \\8afe85fd vusdot.s8 d15, d26, d5[0]
    \\acfcea0d vusdot.s8 q0, q14, q13
    \\86feeb8d vusdot.s8 q4, q11, d11[1]
    \\eefccaec vusmmla.s8 q15, q15, q5
    \\4ef0f5cb wls lr, lr, #2026
    \\11f04bcc wlstp.16 lr, r1, #2198
    \\26f06fc9 wlstp.32 lr, r6, #734
    \\30f067c7 wlstp.64 lr, r0, #3788
    \\00f0c1c7 wlstp.8 lr, r0, #3968
;

pub const a32 =
    \\16f020e3 clrbhb 
    \\45000ee1 crc32b r0, lr, r5
    \\475201e1 crc32cb r5, r1, r7
    \\4c2223e1 crc32ch r2, r3, r12
    \\4e924be1 crc32cw r9, r11, lr
    \\428020e1 crc32h r8, r0, r2
    \\43704ae1 crc32w r7, r10, r3
    \\fbf020e3 dbg #11
    \\6e0060e1 eret 
    \\10f020e3 esb 
    \\7f090de1 hlt #53407
    \\44f07ff5 pssbb 
    \\000ab4f8 rfe r4!
    \\000a10f8 rfeda r0
    \\000a3bf9 rfedb r11!
    \\000a98f8 rfeia r8
    \\000ab0f9 rfeib r0!
    \\000010f1 setpan #0
    \\0605cdf8 srs sp, #6
    \\0105edf8 srs sp!, #1
    \\1c054df8 srsda sp, #28
    \\09056df8 srsda sp!, #9
    \\07054df9 srsdb sp, #7
    \\08056df9 srsdb sp!, #8
    \\0b05cdf8 srsia sp, #11
    \\1805edf8 srsia sp!, #24
    \\0c05cdf9 srsib sp, #12
    \\0205edf9 srsib sp!, #2
    \\3cefa2e6 ssat16 lr, #3, r12
    \\40f07ff5 ssbb 
    \\fedeffe7 trap 
    \\12f020e3 tsb csync
    \\323fe2e6 usat16 r3, #2, r2
    \\2e5d32f3 vabd.f16 d5, d2, d30
    \\e0cd3cf3 vabd.f16 q6, q14, q8
    \\cf79f0ee vabs.f16 s15, s30
    \\2837f5f3 vabs.f16 d19, d24
    \\4c47f5f3 vabs.f16 q10, q6
    \\155e1bf3 vacge.f16 d5, d11, d5
    \\7a6e1af3 vacge.f16 q3, q5, q13
    \\95ce30f3 vacgt.f16 d12, d16, d5
    \\5e8e3cf3 vacgt.f16 q4, q6, q7
    \\28597cee vadd.f16 s11, s24, s17
    \\a72d16f2 vadd.f16 d2, d22, d23
    \\ec8d5cf2 vadd.f16 q12, q14, q14
    \\ee68cefc vcadd.f16 q11, q15, q15, #90
    \\c0a88cfd vcadd.f16 q5, q14, q0, #270
    \\0d18c3fc vcadd.f16 d17, d3, d13, #90
    \\a87883fd vcadd.f16 d7, d19, d24, #270
    \\e6c89cfc vcadd.f32 q6, q14, q11, #90
    \\ca0896fd vcadd.f32 q0, q11, q5, #270
    \\2808d1fc vcadd.f32 d16, d1, d24, #90
    \\2aa89bfd vcadd.f32 d10, d11, d26, #270
    \\2bae1ff2 vceq.f16 d10, d15, d27
    \\0dc5b5f3 vceq.f16 d12, d13, #0.0
    \\6e8e5ef2 vceq.f16 q12, q7, q15
    \\6c25b5f3 vceq.f16 q1, q14, #0.0
    \\88ce53f3 vcge.f16 d28, d19, d8
    \\8984f5f3 vcge.f16 d24, d9, #0.0
    \\cc2e5cf3 vcge.f16 q9, q14, q6
    \\c2e4f5f3 vcge.f16 q15, q1, #0.0
    \\adfe75f3 vcgt.f16 d31, d21, d29
    \\04c4f5f3 vcgt.f16 d28, d4, #0.0
    \\c60e7cf3 vcgt.f16 q8, q14, q3
    \\6244b5f3 vcgt.f16 q2, q9, #0.0
    \\a095b5f3 vcle.f16 d9, d16, #0.0
    \\ccc5b5f3 vcle.f16 q6, q6, #0.0
    \\0df6f5f3 vclt.f16 d31, d13, #0.0
    \\4066f5f3 vclt.f16 q11, q0, #0.0
    \\62c828fc vcmla.f16 q6, q4, q9, #0
    \\c3085afe vcmla.f16 q8, q13, d3[0], #90
    \\a7c8effd vcmla.f16 d28, d31, d23, #270
    \\ab1837fe vcmla.f16 d1, d23, d11[1], #270
    \\6cc8fefc vcmla.f32 q14, q7, q14, #90
    \\c508acfe vcmla.f32 q0, q14, d5[0], #180
    \\0af879fc vcmla.f32 d31, d9, d10, #0
    \\a318d4fe vcmla.f32 d17, d20, d19[0], #90
    \\6459b4ee vcmp.f16 s10, s9
    \\4079b5ee vcmp.f16 s14, #0.0
    \\e6f9b4ee vcmpe.f16 s30, s13
    \\c0b9f5ee vcmpe.f16 s23, #0.0
    \\4056f6f3 vcvt.bf16.f32 d21, q0
    \\26f6b7f3 vcvt.f16.s16 d15, d22
    \\37bcb0f2 vcvt.f16.s16 d11, d23, #16
    \\4866f7f3 vcvt.f16.s16 q11, q4
    \\72ecb5f2 vcvt.f16.s16 q7, q9, #11
    \\c5c9b8ee vcvt.f16.s32 s24, s10
    \\a116f7f3 vcvt.f16.u16 d17, d17
    \\1d1cb3f3 vcvt.f16.u16 d1, d13, #13
    \\cac6b7f3 vcvt.f16.u16 q6, q5
    \\788cbef3 vcvt.f16.u16 q4, q12, #2
    \\4049b8ee vcvt.f16.u32 s8, s0
    \\07d7f7f3 vcvt.s16.f16 d29, d7
    \\174dfaf2 vcvt.s16.f16 d20, d7, #6
    \\6a27f7f3 vcvt.s16.f16 q9, q13
    \\506df2f2 vcvt.s16.f16 q11, q0, #14
    \\ee89bdee vcvt.s32.f16 s16, s29
    \\8867f7f3 vcvt.u16.f16 d22, d8
    \\15adb7f3 vcvt.u16.f16 d10, d5, #9
    \\c247f7f3 vcvt.u16.f16 q10, q1
    \\520dbff3 vcvt.u16.f16 q0, q1, #1
    \\ca59fcee vcvt.u32.f16 s11, s20
    \\0a40f7f3 vcvta.s16.f16 d20, d10
    \\62a0b7f3 vcvta.s16.f16 q5, q9
    \\c8d9bcfe vcvta.s32.f16 s26, s16
    \\a890f7f3 vcvta.u16.f16 d25, d24
    \\e2e0b7f3 vcvta.u16.f16 q7, q9
    \\47a9bcfe vcvta.u32.f16 s20, s14
    \\6d99f3ee vcvtb.bf16.f32 s19, s27
    \\6eeaf3ee vcvtb.f16.f32 s29, s29
    \\4b5bf3ee vcvtb.f16.f64 s11, d11
    \\6fcab2ee vcvtb.f32.f16 s24, s31
    \\6f5bb2ee vcvtb.f64.f16 d5, s31
    \\0103b7f3 vcvtm.s16.f16 d0, d1
    \\4403b7f3 vcvtm.s16.f16 q0, q2
    \\e2e9bffe vcvtm.s32.f16 s28, s5
    \\ac93f7f3 vcvtm.u16.f16 d25, d28
    \\e2a3b7f3 vcvtm.u16.f16 q5, q9
    \\6979bffe vcvtm.u32.f16 s14, s19
    \\2aa1b7f3 vcvtn.s16.f16 d10, d26
    \\6861f7f3 vcvtn.s16.f16 q11, q12
    \\eb39fdfe vcvtn.s32.f16 s7, s23
    \\8fc1b7f3 vcvtn.u16.f16 d12, d15
    \\e2e1f7f3 vcvtn.u16.f16 q15, q9
    \\4f79fdfe vcvtn.u32.f16 s15, s30
    \\2442f7f3 vcvtp.s16.f16 d20, d20
    \\60e2b7f3 vcvtp.s16.f16 q7, q8
    \\e569fefe vcvtp.s32.f16 s13, s11
    \\a0b2b7f3 vcvtp.u16.f16 d11, d16
    \\ce02f7f3 vcvtp.u16.f16 q8, q7
    \\6289befe vcvtp.u32.f16 s16, s5
    \\4939fdee vcvtr.s32.f16 s7, s18
    \\6629bcee vcvtr.u32.f16 s4, s13
    \\c059b3ee vcvtt.bf16.f32 s10, s0
    \\ecdab3ee vcvtt.f16.f32 s26, s25
    \\cb8bb3ee vcvtt.f16.f64 s16, d11
    \\c90ab2ee vcvtt.f32.f16 s0, s18
    \\cd8bf2ee vcvtt.f64.f16 d24, s26
    \\aa898bee vdiv.f16 s16, s23, s21
    \\20bd43fc vdot.bf16 d27, d3, d16
    \\23ad0efe vdot.bf16 d10, d14, d3[1]
    \\4aed0afc vdot.bf16 q7, q5, q5
    \\614d44fe vdot.bf16 q10, q2, d1[1]
    \\a3c9aaee vfma.f16 s24, s21, s7
    \\927c15f2 vfma.f16 d7, d21, d2
    \\f08c5ef2 vfma.f16 q12, q15, q8
    \\360878fc vfmab.bf16 q8, q4, q11
    \\39e874fe vfmab.bf16 q15, q2, d1[3]
    \\1e986dfc vfmal.f16 d25, s26, s28
    \\36e849fe vfmal.f16 d30, s18, s13[0]
    \\df2820fc vfmal.f16 q1, d16, d15
    \\dee840fe vfmal.f16 q15, d16, d6[1]
    \\fc2872fc vfmat.bf16 q9, q9, q14
    \\510834fe vfmat.bf16 q0, q2, d1[0]
    \\4af9efee vfms.f16 s31, s30, s20
    \\94ec30f2 vfms.f16 d14, d16, d4
    \\f8cc36f2 vfms.f16 q6, q11, q12
    \\9398effc vfmsl.f16 d25, s31, s6
    \\b79812fe vfmsl.f16 d9, s5, s15[0]
    \\5ea8eefc vfmsl.f16 q13, d14, d14
    \\5a085dfe vfmsl.f16 q8, d13, d2[1]
    \\ec19daee vfnma.f16 s3, s21, s25
    \\ac6993ee vfnms.f16 s12, s7, s25
    \\c6fab0fe vins.f16 s30, s12
    \\e79bf9ee vjcvt.s32.f64 s19, d23
    \\7c7995ed vldr.16 s14, [r5, #248]
    \\a81f54f2 vmax.f16 d17, d20, d24
    \\e6af5cf2 vmax.f16 q13, q14, q11
    \\a02987fe vmaxnm.f16 s4, s15, s1
    \\bd2f1ff3 vmaxnm.f16 d2, d31, d29
    \\da8f5af3 vmaxnm.f16 q12, q13, q5
    \\85ff7cf2 vmin.f16 d31, d28, d5
    \\60cf70f2 vmin.f16 q14, q0, q8
    \\6fd9c9fe vminnm.f16 s27, s18, s31
    \\b17f75f3 vminnm.f16 d23, d21, d17
    \\5c2f38f3 vminnm.f16 q1, q4, q6
    \\8db90dee vmla.f16 s22, s27, s26
    \\b37d10f2 vmla.f16 d7, d16, d19
    \\42619ff2 vmla.f16 d6, d15, d2[0]
    \\566d54f2 vmla.f16 q11, q2, q3
    \\6cc1daf3 vmla.f16 q14, q5, d4[3]
    \\eae90cee vmls.f16 s28, s25, s21
    \\9f0d31f2 vmls.f16 d0, d17, d15
    \\6255daf2 vmls.f16 d21, d10, d2[2]
    \\dc8d34f2 vmls.f16 q4, q10, q6
    \\ee2594f3 vmls.f16 q1, q10, d6[3]
    \\642c00fc vmmla.bf16 q1, q0, q10
    \\0049b7ee vmov.f16 s8, #1.0
    \\10390fee vmov.f16 s30, r3
    \\90c912ee vmov.f16 r12, s5
    \\666af0fe vmovx.f16 s13, s13
    \\89792cee vmul.f16 s14, s25, s18
    \\9eed54f3 vmul.f16 d30, d20, d14
    \\c279d7f2 vmul.f16 d23, d23, d2[0]
    \\da2d1cf3 vmul.f16 q1, q14, q5
    \\e54998f3 vmul.f16 q2, q12, d5[2]
    \\6639f1ee vneg.f16 s7, s13
    \\84f7f5f3 vneg.f16 d31, d4
    \\ea47f5f3 vneg.f16 q10, q13
    \\cce951ee vnmla.f16 s29, s3, s24
    \\ab491eee vnmls.f16 s8, s29, s23
    \\c1392bee vnmul.f16 s6, s23, s2
    \\898d56f3 vpadd.f16 d24, d22, d9
    \\88ef1df3 vpmax.f16 d14, d29, d8
    \\a85f31f3 vpmin.f16 d5, d17, d24
    \\930b1ef3 vqrdmlah.s16 d0, d30, d3
    \\42bedbf2 vqrdmlah.s16 d27, d11, d2[0]
    \\d46b16f3 vqrdmlah.s16 q3, q11, q2
    \\64ae9af3 vqrdmlah.s16 q5, q5, d4[2]
    \\9c9b27f3 vqrdmlah.s32 d9, d23, d12
    \\e4bea5f2 vqrdmlah.s32 d11, d21, d4[1]
    \\f8ab2af3 vqrdmlah.s32 q5, q13, q12
    \\6f8ea2f3 vqrdmlah.s32 q4, q1, d15[1]
    \\bbfc53f3 vqrdmlsh.s16 d31, d19, d27
    \\62dfdaf2 vqrdmlsh.s16 d29, d10, d2[2]
    \\fecc14f3 vqrdmlsh.s16 q6, q10, q15
    \\4faf90f3 vqrdmlsh.s16 q5, q0, d7[1]
    \\3e3c25f3 vqrdmlsh.s32 d3, d5, d30
    \\ce1fe8f2 vqrdmlsh.s32 d17, d24, d14[0]
    \\fe8c6af3 vqrdmlsh.s32 q12, q13, q15
    \\6fafe2f3 vqrdmlsh.s32 q13, q1, d15[1]
    \\02d5b7f3 vrecpe.f16 d13, d2
    \\64c5f7f3 vrecpe.f16 q14, q10
    \\93ff5ff2 vrecps.f16 d31, d31, d3
    \\f0af1cf2 vrecps.f16 q5, q14, q8
    \\66e9b8fe vrinta.f16 s28, s13
    \\0f95b6f3 vrinta.f16 d9, d15
    \\6845b6f3 vrinta.f16 q2, q12
    \\4f69bbfe vrintm.f16 s12, s30
    \\8f06b6f3 vrintm.f16 d0, d15
    \\ec66b6f3 vrintm.f16 q3, q14
    \\4109b9fe vrintn.f16 s0, s2
    \\2c44f6f3 vrintn.f16 d20, d28
    \\6ca4b6f3 vrintn.f16 q5, q14
    \\6cb9bafe vrintp.f16 s22, s25
    \\a5b7f6f3 vrintp.f16 d27, d21
    \\c607f6f3 vrintp.f16 q8, q3
    \\6e79b6ee vrintr.f16 s14, s29
    \\6dbaf6ee vrintr.f32 s23, s27
    \\482bf6ee vrintr.f64 d18, d8
    \\40a9b7ee vrintx.f16 s20, s0
    \\a624f6f3 vrintx.f16 d18, d22
    \\e8e4b6f3 vrintx.f16 q7, q12
    \\e8d9b6ee vrintz.f16 s26, s17
    \\a555f6f3 vrintz.f16 d21, d21
    \\c6c5f6f3 vrintz.f16 q14, q3
    \\8615b7f3 vrsqrte.f16 d1, d6
    \\c4e5f7f3 vrsqrte.f16 q15, q2
    \\988f75f2 vrsqrts.f16 d24, d21, d8
    \\788f32f2 vrsqrts.f16 q4, q1, q12
    \\044d68fc vsdot.s8 d20, d8, d4
    \\84dd21fe vsdot.s8 d13, d17, d4[0]
    \\46ad20fc vsdot.s8 q5, q0, q3
    \\e64d62fe vsdot.s8 q10, q9, d6[1]
    \\008902fe vseleq.f16 s16, s4, s0
    \\832a41fe vseleq.f32 s5, s3, s6
    \\a8db05fe vseleq.f64 d13, d21, d24
    \\aef92bfe vselge.f16 s30, s23, s29
    \\0eea6bfe vselge.f32 s29, s22, s28
    \\ac9b21fe vselge.f64 d9, d17, d28
    \\00f977fe vselgt.f16 s31, s14, s0
    \\a44a7efe vselgt.f32 s9, s29, s9
    \\23db3cfe vselgt.f64 d13, d12, d19
    \\84e950fe vselvs.f16 s29, s1, s8
    \\017a1efe vselvs.f32 s14, s28, s2
    \\a1eb1bfe vselvs.f64 d14, d27, d17
    \\60cc6efc vsmmla.s8 q14, q7, q8
    \\c099f1ee vsqrt.f16 s19, s0
    \\f8a9c9ed vstr.16 s21, [r9, #496]
    \\63e97cee vsub.f16 s29, s24, s7
    \\a41d7ff2 vsub.f16 d17, d31, d20
    \\4e8d38f2 vsub.f16 q4, q4, q7
    \\147dccfe vsudot.u8 d23, d12, d4[0]
    \\fcedc8fe vsudot.u8 q15, q12, d12[1]
    \\388d24fc vudot.u8 d8, d4, d24
    \\938d2cfe vudot.u8 d8, d28, d3[0]
    \\74ed28fc vudot.u8 q7, q4, q10
    \\f4ad6afe vudot.u8 q13, q13, d4[1]
    \\da0c62fc vummla.u8 q8, q9, q5
    \\868da7fc vusdot.s8 d8, d23, d6
    \\85fd8afe vusdot.s8 d15, d26, d5[0]
    \\ea0dacfc vusdot.s8 q0, q14, q13
    \\eb8d86fe vusdot.s8 q4, q11, d11[1]
    \\caeceefc vusmmla.s8 q15, q15, q5
;
