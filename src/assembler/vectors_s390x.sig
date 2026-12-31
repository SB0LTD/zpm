//! Known encodings of z/Architecture for vectors_test.sig: vectors, decimal and hexadecimal floating point,
//! and what else s390x_table.sig has. Plain data; the bytes were checked against another assembler.

pub const known =
    \\e784dee6b006 vl %v8, 3814(%r4,%r13), 11
    \\e7615c43000e vst %v6, 3139(%r1,%r5)
    \\e7e66eca9036 vlm %v14, %v6, 3786(%r6), 9
    \\e7a47566003e vstm %v10, %v4, 1382(%r7)
    \\e7ae5ed09807 vlbb %v26, 3792(%r14,%r5), 9
    \\e74cb5c61027 lcbb %r4, 1478(%r12,%r11), 1
    \\e73129a40837 vll %v19, %r1, 2468(%r2)
    \\e7c4c850083f vstl %v28, %r4, 2128(%r12)
    \\e60f9f309137 vlrlr %v25, %r15, 3888(%r9)
    \\e608c01a903f vstrlr %v9, %r8, 26(%r12)
    \\e65d3e034135 vlrl %v20, 3587(%r3), 93
    \\e691578a703d vstrl %v7, 1930(%r5), 145
    \\e6c0c4782034 vpkz %v2, 1144(%r12), 192
    \\e6db5f0b013c vupkz %v16, 3851(%r5), 219
    \\e7ebd3c56000 vleb %v14, 965(%r11,%r13), 6
    \\e75c2b331008 vsteb %v5, 2867(%r12,%r2), 1
    \\e7f000409840 vleib %v31, 64, 9
    \\e7f5d6653001 vleh %v15, 1637(%r5,%r13), 3
    \\e70e319e6009 vsteh %v0, 414(%r14,%r3), 6
    \\e7f0ffb52041 vleih %v15, -75, 2
    \\e7061c731002 vleg %v0, 3187(%r6,%r1), 1
    \\e7dcf8c9100a vsteg %v13, 2249(%r12,%r15), 1
    \\e790ffd51042 vleig %v9, -43, 1
    \\e73381f63003 vlef %v3, 502(%r3,%r8), 3
    \\e7717ee9180b vstef %v23, 3817(%r1,%r7), 1
    \\e7d000572043 vleif %v13, 87, 2
    \\e66980632801 vlebrh %v22, 99(%r9,%r8), 2
    \\e6bbb0131809 vstebrh %v27, 19(%r11,%r11), 1
    \\e647c0671002 vlebrg %v4, 103(%r7,%r12), 1
    \\e62a96c9100a vstebrg %v2, 1737(%r10,%r9), 1
    \\e67ffe091803 vlebrf %v23, 3593(%r15,%r15), 1
    \\e625dcf6200b vstebrf %v2, 3318(%r5,%r13), 2
    \\e751fb023804 vllez %v21, 2818(%r1,%r15), 3
    \\e732fa890804 vllezb %v19, 2697(%r2,%r15)
    \\e7ca27df1004 vllezh %v12, 2015(%r10,%r2)
    \\e7ecdced2804 vllezf %v30, 3309(%r12,%r13)
    \\e7aeefa33804 vllezg %v26, 4003(%r14,%r14)
    \\e706eee66804 vllezlf %v16, 3814(%r6,%r14)
    \\e6b5f1f89804 vllebrz %v27, 504(%r5,%r15), 9
    \\e61451da1804 vllebrzh %v17, 474(%r4,%r5)
    \\e68b65272004 vllebrzf %v8, 1319(%r11,%r6)
    \\e6589da53804 vllebrzg %v21, 3493(%r8,%r9)
    \\e66739b86804 vllebrze %v22, 2488(%r7,%r3)
    \\e77859e77805 vlrep %v23, 2535(%r8,%r5), 7
    \\e79871180005 vlrepb %v9, 280(%r8,%r7)
    \\e75bf04d1805 vlreph %v21, 77(%r11,%r15)
    \\e78f168e2805 vlrepf %v24, 1678(%r15,%r1)
    \\e704ef083805 vlrepg %v16, 3848(%r4,%r14)
    \\e69aa0494005 vlbrrep %v9, 73(%r10,%r10), 4
    \\e698e8ee1805 vlbrreph %v25, 2286(%r8,%r14)
    \\e6e782272805 vlbrrepf %v30, 551(%r7,%r8)
    \\e672370d3805 vlbrrepg %v23, 1805(%r2,%r3)
    \\e61180494806 vlbr %v17, 73(%r1,%r8), 4
    \\e63b31641806 vlbrh %v19, 356(%r11,%r3)
    \\e6997dfb2006 vlbrf %v9, 3579(%r9,%r7)
    \\e6e8fa093006 vlbrg %v14, 2569(%r8,%r15)
    \\e646e5364806 vlbrq %v20, 1334(%r6,%r14)
    \\e604d30b600e vstbr %v0, 779(%r4,%r13), 6
    \\e626a4bb180e vstbrh %v18, 1211(%r6,%r10)
    \\e66ea46f200e vstbrf %v6, 1135(%r14,%r10)
    \\e6fbda4a380e vstbrg %v31, 2634(%r11,%r13)
    \\e6f34380480e vstbrq %v31, 896(%r3,%r4)
    \\e603fe4c6007 vler %v0, 3660(%r3,%r15), 6
    \\e67414c71007 vlerh %v7, 1223(%r4,%r1)
    \\e6cd13a42807 vlerf %v28, 932(%r13,%r1)
    \\e656c3673807 vlerg %v21, 871(%r6,%r12)
    \\e6793ed9300f vster %v7, 3801(%r9,%r3), 3
    \\e6a59bce180f vsterh %v26, 3022(%r5,%r9)
    \\e6b37882200f vsterf %v11, 2178(%r3,%r7)
    \\e6a19e1f300f vsterg %v10, 3615(%r1,%r9)
    \\e7648ffb3c13 vgef %v22, 4091(%v20,%r8), 3
    \\e7ab39211c12 vgeg %v26, 2337(%v27,%r3), 1
    \\e7b9312d1c1b vscef %v27, 301(%v25,%r3), 1
    \\e7efdfb9101a vsceg %v14, 4025(%v15,%r13), 1
    \\e76600000056 vlr %v6, %v6
    \\e7c0c8c96421 vlgv %r12, %v16, 2249(%r12), 6
    \\e7a1698e0021 vlgvb %r10, %v1, 2446(%r6)
    \\e7896f2c1421 vlgvh %r8, %v25, 3884(%r6)
    \\e74e67882021 vlgvf %r4, %v14, 1928(%r6)
    \\e741854c3021 vlgvg %r4, %v1, 1356(%r8)
    \\e7d8ba1dc822 vlvg %v29, %r8, 2589(%r11), 12
    \\e788dcb30822 vlvgb %v24, %r8, 3251(%r13)
    \\e7a161d21822 vlvgh %v26, %r1, 466(%r6)
    \\e76c37a72822 vlvgf %v22, %r12, 1959(%r3)
    \\e7add1ad3022 vlvgg %v10, %r13, 429(%r13)
    \\e758c0000862 vlvgp %v21, %r8, %r12
    \\e730084d0044 vgbm %v3, 2125
    \\e77000000844 vzero %v23
    \\e7c0ffff0844 vone %v28
    \\e7e0ffa71845 vrepi %v30, -89, 1
    \\e7a000280845 vrepib %v26, 40
    \\e720ffb81845 vrepih %v18, -72
    \\e780ffe32045 vrepif %v8, -29
    \\e710fff13845 vrepig %v17, -15
    \\e7e0952d6046 vgm %v14, 149, 45, 6
    \\e7402bff0846 vgmb %v20, 43, 255
    \\e77008781846 vgmh %v23, 8, 120
    \\e78098382046 vgmf %v8, 152, 56
    \\e75051ef3046 vgmg %v5, 81, 239
    \\e74b7afe6c4d vrep %v20, %v27, 31486, 6
    \\e7c557b3084d vrepb %v28, %v5, 22451
    \\e70c3950184d vreph %v16, %v12, 14672
    \\e75b54c02c4d vrepf %v21, %v27, 21696
    \\e771af5a344d vrepg %v7, %v17, 44890
    \\e763c0000c8c vperm %v22, %v19, %v12, %v0
    \\e726a000738d vsel %v2, %v6, %v26, %v23
    \\e75620002084 vpdi %v5, %v6, %v2, 2
    \\e7e220000e85 vbperm %v30, %v18, %v18
    \\e7b7b5008e89 vblend %v27, %v23, %v27, %v8, 5
    \\e74cf000d689 vblendb %v4, %v28, %v31, %v13
    \\e77ba1005b89 vblendh %v23, %v11, %v26, %v21
    \\e725f2009789 vblendf %v2, %v21, %v31, %v25
    \\e70fd300e189 vblendg %v0, %v15, %v13, %v30
    \\e7c11400fa89 vblendq %v28, %v1, %v17, %v15
    \\e704106a8488 veval %v0, %v20, %v1, %v8, 106
    \\e7b410006a61 vmrh %v27, %v4, %v17, 6
    \\e79380000661 vmrhb %v9, %v19, %v24
    \\e7a0d0001a61 vmrhh %v26, %v0, %v29
    \\e7be50002c61 vmrhf %v27, %v30, %v5
    \\e7da40003c61 vmrhg %v29, %v26, %v4
    \\e7f31000a260 vmrl %v15, %v3, %v17, 10
    \\e71b60000e60 vmrlb %v17, %v27, %v22
    \\e7d890001e60 vmrlh %v29, %v24, %v25
    \\e7cf00002860 vmrlf %v28, %v15, %v0
    \\e7b650003860 vmrlg %v27, %v6, %v5
    \\e7b710001694 vpk %v11, %v23, %v17, 1
    \\e7bb70001294 vpkh %v11, %v11, %v23
    \\e77a50002094 vpkf %v7, %v10, %v5
    \\e7b850003294 vpkg %v11, %v8, %v21
    \\e74ff0506097 vpks %v4, %v15, %v15, 6, 5
    \\e723a0001097 vpksh %v2, %v3, %v10
    \\e75890101697 vpkshs %v5, %v24, %v25
    \\e7bd50002497 vpksf %v11, %v29, %v5
    \\e7d430102497 vpksfs %v13, %v20, %v3
    \\e74590003297 vpksg %v4, %v5, %v25
    \\e77420103297 vpksgs %v7, %v4, %v18
    \\e71c1060e095 vpkls %v1, %v12, %v1, 14, 6
    \\e76480001a95 vpklsh %v22, %v4, %v24
    \\e74770101a95 vpklshs %v20, %v7, %v23
    \\e71250002e95 vpklsf %v17, %v18, %v21
    \\e7faa0102495 vpklsfs %v15, %v26, %v10
    \\e7a1f0003695 vpklsg %v10, %v17, %v31
    \\e73860103295 vpklsgs %v3, %v8, %v22
    \\e7890000445f vseg %v8, %v25, 4
    \\e77c0000085f vsegb %v23, %v12
    \\e7c000001c5f vsegh %v28, %v16
    \\e7e70000205f vsegf %v14, %v7
    \\e7e9000048d7 vuph %v30, %v9, 4
    \\e779000000d7 vuphb %v7, %v9
    \\e7b6000014d7 vuphh %v11, %v22
    \\e76e000020d7 vuphf %v6, %v14
    \\e7e000003cd7 vuphg %v30, %v16
    \\e706000098d5 vuplh %v16, %v6, 9
    \\e7eb000004d5 vuplhb %v14, %v27
    \\e74500001cd5 vuplhh %v20, %v21
    \\e7d500002cd5 vuplhf %v29, %v21
    \\e703000034d5 vuplhg %v0, %v19
    \\e7b4000064d6 vupl %v11, %v20, 6
    \\e7a9000008d6 vuplb %v26, %v9
    \\e78f000018d6 vuplhw %v24, %v15
    \\e79a000020d6 vuplf %v9, %v10
    \\e76400003cd6 vuplg %v22, %v20
    \\e70b000098d4 vupll %v16, %v11, 9
    \\e7cb000000d4 vupllb %v12, %v11
    \\e740000014d4 vupllh %v4, %v16
    \\e7fc000028d4 vupllf %v31, %v12
    \\e70a000038d4 vupllg %v16, %v10
    \\e7de00006454 vgem %v13, %v30, 6
    \\e74700000c54 vgemb %v20, %v23
    \\e76900001854 vgemh %v22, %v9
    \\e7eb00002c54 vgemf %v30, %v27
    \\e71f00003c54 vgemg %v17, %v31
    \\e73300004c54 vgemq %v19, %v19
    \\e7dc70006af3 va %v29, %v12, %v23, 6
    \\e7fa200006f3 vab %v15, %v26, %v18
    \\e723e00018f3 vah %v18, %v3, %v14
    \\e72de00026f3 vaf %v2, %v29, %v30
    \\e79b700036f3 vag %v9, %v27, %v23
    \\e754d0004af3 vaq %v21, %v4, %v29
    \\e783500016f1 vacc %v8, %v19, %v21, 1
    \\e75d900006f1 vaccb %v5, %v29, %v25
    \\e7e110001ef1 vacch %v30, %v17, %v17
    \\e707300024f1 vaccf %v0, %v23, %v3
    \\e746c00038f1 vaccg %v20, %v6, %v12
    \\e734700046f1 vaccq %v3, %v20, %v23
    \\e7cb500026f7 vs %v12, %v27, %v21, 2
    \\e75270000ef7 vsb %v21, %v18, %v23
    \\e786800016f7 vsh %v8, %v22, %v24
    \\e770800020f7 vsf %v7, %v0, %v8
    \\e794a00036f7 vsg %v9, %v20, %v26
    \\e71cd00046f7 vsq %v1, %v28, %v29
    \\e720d0001ef5 vscbi %v18, %v16, %v29, 1
    \\e7e100000ef5 vscbib %v30, %v17, %v16
    \\e73890001af5 vscbih %v19, %v8, %v25
    \\e7c8500024f5 vscbif %v12, %v24, %v5
    \\e70200003cf5 vscbig %v16, %v18, %v0
    \\e711900042f5 vscbiq %v1, %v1, %v25
    \\e7b2900040f2 vavg %v11, %v2, %v9, 4
    \\e7c4300004f2 vavgb %v12, %v20, %v3
    \\e72d200018f2 vavgh %v18, %v13, %v2
    \\e774700028f2 vavgf %v23, %v4, %v7
    \\e72000003af2 vavgg %v18, %v0, %v16
    \\e796700042f2 vavgq %v9, %v6, %v23
    \\e760a00048f0 vavgl %v22, %v0, %v10, 4
    \\e7aa300004f0 vavglb %v10, %v26, %v3
    \\e77c900014f0 vavglh %v7, %v28, %v9
    \\e7e360002cf0 vavglf %v30, %v19, %v6
    \\e7ab400034f0 vavglg %v10, %v27, %v4
    \\e7bb700042f0 vavglq %v11, %v11, %v23
    \\e7c3000060ff vmx %v12, %v3, %v0, 6
    \\e76bb00002ff vmxb %v6, %v11, %v27
    \\e72d600016ff vmxh %v2, %v29, %v22
    \\e7ccc00026ff vmxf %v12, %v28, %v28
    \\e7d2400034ff vmxg %v13, %v18, %v4
    \\e75d600042ff vmxq %v5, %v13, %v22
    \\e7ec600070fd vmxl %v14, %v12, %v6, 7
    \\e727a0000afd vmxlb %v18, %v7, %v26
    \\e7e960001cfd vmxlh %v30, %v25, %v6
    \\e780e0002afd vmxlf %v24, %v0, %v30
    \\e7a1a0003afd vmxlg %v26, %v1, %v26
    \\e755200040fd vmxlq %v5, %v5, %v2
    \\e7d970004cfe vmn %v29, %v25, %v7, 4
    \\e7e5b00000fe vmnb %v14, %v5, %v11
    \\e71470001afe vmnh %v17, %v4, %v23
    \\e7bdc00020fe vmnf %v11, %v13, %v12
    \\e72c700034fe vmng %v2, %v28, %v7
    \\e7c6900046fe vmnq %v12, %v22, %v25
    \\e7ac900036fc vmnl %v10, %v28, %v25, 3
    \\e7d4500002fc vmnlb %v13, %v4, %v21
    \\e74ea00010fc vmnlh %v4, %v14, %v10
    \\e71ee00020fc vmnlf %v1, %v14, %v14
    \\e70bd00038fc vmnlg %v16, %v11, %v13
    \\e73a70004cfc vmnlq %v19, %v26, %v7
    \\e78b30001aa3 vmh %v24, %v11, %v19, 1
    \\e7bbf00008a3 vmhb %v27, %v11, %v15
    \\e75b20001ca3 vmhh %v21, %v27, %v2
    \\e748500028a3 vmhf %v20, %v8, %v5
    \\e76bd00032a3 vmhg %v6, %v11, %v29
    \\e796400040a3 vmhq %v9, %v6, %v4
    \\e7e3200058a1 vmlh %v30, %v3, %v2, 5
    \\e73890000ca1 vmlhb %v19, %v24, %v9
    \\e742500014a1 vmlhh %v4, %v18, %v5
    \\e762600020a1 vmlhf %v6, %v2, %v6
    \\e7aa00003ca1 vmlhg %v26, %v26, %v0
    \\e7e7000042a1 vmlhq %v14, %v7, %v16
    \\e75cb00024a6 vme %v5, %v28, %v11, 2
    \\e79a900004a6 vmeb %v9, %v26, %v9
    \\e7c4e0001ca6 vmeh %v28, %v20, %v14
    \\e711c0002ca6 vmef %v17, %v17, %v12
    \\e7c8a0003ca6 vmeg %v28, %v24, %v10
    \\e7a580002ca4 vmle %v26, %v21, %v8, 2
    \\e76c600006a4 vmleb %v6, %v28, %v22
    \\e72d60001ca4 vmleh %v18, %v29, %v6
    \\e7f0300028a4 vmlef %v31, %v0, %v3
    \\e7abc00032a4 vmleg %v10, %v11, %v28
    \\e752d0006ca7 vmo %v21, %v18, %v13, 6
    \\e720b00000a7 vmob %v2, %v0, %v11
    \\e787900010a7 vmoh %v8, %v7, %v9
    \\e7e8e00022a7 vmof %v14, %v8, %v30
    \\e7daa0003aa7 vmog %v29, %v10, %v26
    \\e7b5200094a5 vmlo %v11, %v21, %v2, 9
    \\e782200000a5 vmlob %v8, %v2, %v2
    \\e75990001ca5 vmloh %v21, %v25, %v9
    \\e770b0002ea5 vmlof %v23, %v16, %v27
    \\e7d6900030a5 vmlog %v13, %v6, %v9
    \\e751800076b4 vgfm %v5, %v17, %v24, 7
    \\e716e0000ab4 vgfmb %v17, %v6, %v30
    \\e704700016b4 vgfmh %v0, %v20, %v23
    \\e78440002eb4 vgfmf %v24, %v20, %v20
    \\e7f0c0003ab4 vgfmg %v31, %v0, %v28
    \\e7fd30003c64 vsum %v31, %v29, %v3, 3
    \\e78150000264 vsumb %v8, %v1, %v21
    \\e7e800001064 vsumh %v14, %v8, %v0
    \\e7d460001865 vsumg %v29, %v4, %v6, 1
    \\e75390001265 vsumgh %v5, %v3, %v25
    \\e75f50002c65 vsumgf %v21, %v31, %v5
    \\e7c170006c67 vsumq %v28, %v17, %v7, 6
    \\e7b040002267 vsumqf %v11, %v0, %v20
    \\e76430003667 vsumqg %v6, %v20, %v19
    \\e77740001c73 verllv %v23, %v23, %v4, 1
    \\e74160000473 verllvb %v4, %v17, %v6
    \\e77470001273 verllvh %v7, %v4, %v23
    \\e74730002e73 verllvf %v20, %v23, %v19
    \\e7b7a0003473 verllvg %v11, %v23, %v10
    \\e7bf80001070 veslv %v11, %v15, %v8, 1
    \\e74390000e70 veslvb %v20, %v19, %v25
    \\e783a0001070 veslvh %v8, %v3, %v10
    \\e76190002470 veslvf %v6, %v17, %v9
    \\e7c560003070 veslvg %v12, %v5, %v6
    \\e7aad000167a vesrav %v10, %v26, %v29, 1
    \\e7a5a000007a vesravb %v10, %v5, %v10
    \\e781b0001a7a vesravh %v24, %v1, %v27
    \\e7670000207a vesravf %v6, %v7, %v0
    \\e7bde0003c7a vesravg %v27, %v29, %v14
    \\e7ee5000fa78 vesrlv %v30, %v14, %v21, 15
    \\e71f50000a78 vesrlvb %v17, %v15, %v21
    \\e72030001478 vesrlvh %v2, %v16, %v3
    \\e785c0002c78 vesrlvf %v24, %v21, %v12
    \\e773f0003a78 vesrlvg %v23, %v3, %v31
    \\e7c320007ca2 vml %v28, %v19, %v2, 7
    \\e762400002a2 vmlb %v6, %v2, %v20
    \\e7fff00012a2 vmlhw %v15, %v15, %v31
    \\e7f4e00028a2 vmlf %v31, %v4, %v14
    \\e7d620003ca2 vmlg %v29, %v22, %v2
    \\e76b500040a2 vmlq %v6, %v11, %v5
    \\e7120700afae vmae %v17, %v18, %v16, %v26, 7
    \\e7fba000f5ae vmaeb %v15, %v27, %v10, %v31
    \\e7df210010ae vmaeh %v13, %v15, %v2, %v1
    \\e7a29200cbae vmaef %v26, %v2, %v25, %v28
    \\e7e25300adae vmaeg %v30, %v18, %v5, %v26
    \\e70fea006eac vmale %v16, %v31, %v30, %v6, 10
    \\e71a40004cac vmaleb %v17, %v26, %v4, %v4
    \\e7da6100cdac vmaleh %v29, %v26, %v6, %v28
    \\e77f720059ac vmalef %v23, %v15, %v7, %v21
    \\e7e0d3000bac vmaleg %v30, %v0, %v29, %v16
    \\e734c1007caf vmao %v19, %v20, %v12, %v7, 1
    \\e73140002caf vmaob %v19, %v17, %v4, %v2
    \\e787510092af vmaoh %v8, %v7, %v21, %v9
    \\e7bee20008af vmaof %v27, %v14, %v14, %v0
    \\e7d74300c2af vmaog %v13, %v7, %v20, %v12
    \\e7020c0002ad vmalo %v0, %v2, %v16, %v0, 12
    \\e776d0007cad vmalob %v23, %v22, %v13, %v7
    \\e7c9d10024ad vmaloh %v12, %v25, %v13, %v2
    \\e76af20079ad vmalof %v22, %v10, %v15, %v23
    \\e7c753003ead vmalog %v28, %v23, %v21, %v3
    \\e725a2009dab vmah %v18, %v21, %v10, %v25, 2
    \\e760e00007ab vmahb %v6, %v16, %v30, %v16
    \\e7bed100fbab vmahh %v27, %v14, %v29, %v31
    \\e76a52009bab vmahf %v22, %v10, %v21, %v25
    \\e7dc8300a6ab vmahg %v13, %v28, %v24, %v10
    \\e7500400cfab vmahq %v21, %v16, %v16, %v28
    \\e7d373000aa9 vmalh %v29, %v3, %v23, %v0, 3
    \\e7d5b000b4a9 vmalhb %v13, %v21, %v11, %v11
    \\e7870100b0a9 vmalhh %v8, %v7, %v0, %v11
    \\e76f8200f0a9 vmalhf %v6, %v15, %v8, %v15
    \\e7eec3006ca9 vmalhg %v30, %v30, %v12, %v6
    \\e732d400efa9 vmalhq %v19, %v18, %v29, %v30
    \\e741f3001ebc vgfma %v20, %v17, %v31, %v1, 3
    \\e716600099bc vgfmab %v17, %v6, %v6, %v25
    \\e78751008fbc vgfmah %v24, %v23, %v21, %v24
    \\e7754200f6bc vgfmaf %v7, %v21, %v20, %v15
    \\e7e7c30091bc vgfmag %v14, %v7, %v12, %v25
    \\e7a339003dbb vac %v26, %v19, %v3, %v19, 9
    \\e7ae240089bb vacq %v26, %v14, %v2, %v24
    \\e73a870017b9 vaccc %v3, %v26, %v24, %v17, 7
    \\e7b85400dcb9 vacccq %v27, %v24, %v5, %v13
    \\e7a0c700cabf vsbi %v26, %v0, %v28, %v12, 7
    \\e7bda400c9bf vsbiq %v27, %v13, %v10, %v28
    \\e755bd009cbd vsbcbi %v21, %v21, %v11, %v9, 13
    \\e73c0400c5bd vsbcbiq %v3, %v28, %v0, %v28
    \\e7e245000daa vmal %v30, %v18, %v4, %v16, 5
    \\e77c00002faa vmalb %v23, %v28, %v16, %v18
    \\e709710072aa vmalhw %v0, %v9, %v23, %v7
    \\e7ec62005caa vmalf %v30, %v28, %v6, %v5
    \\e7d7730096aa vmalg %v13, %v23, %v23, %v9
    \\e73c540014aa vmalq %v3, %v28, %v5, %v1
    \\e7e5af9076b8 vmsl %v14, %v21, %v26, %v7, 15, 9
    \\e7e4f3305cb8 vmslg %v30, %v20, %v15, %v5, 3
    \\e793b00fd2b2 vd %v9, %v3, %v27, 13, 15
    \\e70cc00624b2 vdf %v0, %v28, %v12, 6
    \\e76c500f3ab2 vdg %v22, %v12, %v21, 15
    \\e789e00740b2 vdq %v8, %v9, %v14, 7
    \\e7e6900b7ab0 vdl %v30, %v6, %v25, 7, 11
    \\e72ea0032cb0 vdlf %v18, %v30, %v10, 3
    \\e71490063ab0 vdlg %v17, %v4, %v25, 6
    \\e765100742b0 vdlq %v6, %v5, %v17, 7
    \\e7f4100362b3 vr %v15, %v4, %v17, 6, 3
    \\e767200326b3 vrf %v6, %v23, %v18, 3
    \\e71850063cb3 vrg %v17, %v24, %v5, 6
    \\e71080054eb3 vrq %v17, %v16, %v24, 5
    \\e7e9d00362b1 vrl %v14, %v9, %v29, 6, 3
    \\e7c900072eb1 vrlf %v28, %v25, %v16, 7
    \\e733f0043ab1 vrlg %v19, %v3, %v31, 4
    \\e7fb000746b1 vrlq %v15, %v27, %v16, 7
    \\e75200002cde vlc %v21, %v18, 2
    \\e7c7000004de vlcb %v12, %v23
    \\e7b9000018de vlch %v27, %v9
    \\e764000028de vlcf %v22, %v4
    \\e789000038de vlcg %v24, %v9
    \\e7c6000040de vlcq %v12, %v6
    \\e72b000020df vlp %v2, %v11, 2
    \\e74800000cdf vlpb %v20, %v24
    \\e7be000018df vlph %v27, %v14
    \\e710000024df vlpf %v1, %v16
    \\e7a100003cdf vlpg %v26, %v17
    \\e76d000040df vlpq %v6, %v13
    \\e7d30000f853 vclz %v29, %v3, 15
    \\e79600000c53 vclzb %v25, %v22
    \\e73000001c53 vclzh %v19, %v16
    \\e72a00002453 vclzf %v2, %v26
    \\e7fe00003853 vclzg %v31, %v14
    \\e76100004453 vclzq %v6, %v17
    \\e7650000cc52 vctz %v22, %v21, 12
    \\e7d000000c52 vctzb %v29, %v16
    \\e72500001852 vctzh %v18, %v5
    \\e71700002052 vctzf %v1, %v7
    \\e70e00003052 vctzg %v0, %v14
    \\e74e00004052 vctzq %v4, %v14
    \\e70500005050 vpopct %v0, %v5, 5
    \\e7f400000050 vpopctb %v15, %v4
    \\e75300001450 vpopcth %v5, %v19
    \\e7ed00002850 vpopctf %v30, %v13
    \\e76000003450 vpopctg %v6, %v16
    \\e7b0000068db vec %v27, %v0, 6
    \\e771000000db vecb %v7, %v1
    \\e770000018db vech %v23, %v0
    \\e763000024db vecf %v6, %v19
    \\e793000030db vecg %v9, %v3
    \\e7ed000048db vecq %v30, %v13
    \\e7d1000020d9 vecl %v13, %v1, 2
    \\e755000004d9 veclb %v5, %v21
    \\e78a000018d9 veclh %v24, %v10
    \\e7d9000024d9 veclf %v13, %v25
    \\e71b000034d9 veclg %v1, %v27
    \\e72b00004cd9 veclq %v18, %v27
    \\e7c010000a66 vcksm %v28, %v0, %v17
    \\e74f50000a68 vn %v20, %v15, %v21
    \\e730b0000669 vnc %v3, %v16, %v27
    \\e753b0000c6a vo %v21, %v19, %v11
    \\e72650000a6b vno %v18, %v6, %v21
    \\e7d6e000006c vnx %v13, %v6, %v14
    \\e7779000086d vx %v23, %v7, %v9
    \\e7557000026e vnn %v5, %v5, %v23
    \\e7480000066f voc %v4, %v24, %v16
    \\e76c60000874 vsl %v22, %v12, %v6
    \\e7c570000675 vslb %v12, %v21, %v23
    \\e7380000087c vsrl %v19, %v8, %v0
    \\e74b6000087d vsrlb %v20, %v11, %v6
    \\e77320000e7e vsra %v23, %v19, %v18
    \\e73910000a7f vsrab %v19, %v9, %v17
    \\e7399000086b vnot %v19, %v9
    \\e790000008d8 vtm %v25, %v0
    \\e71bbb60a830 vesl %v17, %v11, 2912(%r11), 10
    \\e772c2f80c30 veslb %v23, %v18, 760(%r12)
    \\e74351561430 veslh %v4, %v19, 342(%r5)
    \\e72cdf092430 veslf %v2, %v28, 3849(%r13)
    \\e72341983c30 veslg %v18, %v19, 408(%r4)
    \\e7c95b751433 verll %v12, %v25, 2933(%r5), 1
    \\e71bb9210033 verllb %v1, %v11, 2337(%r11)
    \\e729db841433 verllh %v2, %v25, 2948(%r13)
    \\e75ac9ca2033 verllf %v5, %v10, 2506(%r12)
    \\e7b4e5b13433 verllg %v11, %v20, 1457(%r14)
    \\e79a920a7c38 vesrl %v25, %v26, 522(%r9), 7
    \\e768127c0838 vesrlb %v22, %v8, 636(%r1)
    \\e7c6ea2a1438 vesrlh %v12, %v22, 2602(%r14)
    \\e720f2c92c38 vesrlf %v18, %v16, 713(%r15)
    \\e785364f3c38 vesrlg %v24, %v21, 1615(%r3)
    \\e7c3e126203a vesra %v12, %v3, 294(%r14), 2
    \\e7ea7b0e0c3a vesrab %v30, %v26, 2830(%r7)
    \\e72089d31c3a vesrah %v18, %v16, 2515(%r8)
    \\e79bd29e283a vesraf %v25, %v11, 670(%r13)
    \\e7a2bfe8343a vesrag %v10, %v18, 4072(%r11)
    \\e7a5d015ea72 verim %v26, %v5, %v29, 21, 14
    \\e7fe00100272 verimb %v15, %v14, %v16, 16
    \\e7f2407e1a72 verimh %v31, %v2, %v20, 126
    \\e76b60222272 verimf %v6, %v11, %v22, 34
    \\e7e2f0203a72 verimg %v30, %v2, %v31, 32
    \\e7e220840477 vsldb %v14, %v18, %v2, 132
    \\e719e0e20686 vsld %v1, %v25, %v30, 226
    \\e7b650cb0e87 vsrd %v27, %v22, %v21, 203
    \\e7da90c06af8 vceq %v29, %v10, %v25, 6, 12
    \\e7c8c00002f8 vceqb %v12, %v8, %v28
    \\e76f40100af8 vceqbs %v22, %v15, %v20
    \\e7f4f00012f8 vceqh %v15, %v4, %v31
    \\e711001016f8 vceqhs %v1, %v17, %v16
    \\e73730002ef8 vceqf %v19, %v23, %v19
    \\e71890102cf8 vceqfs %v17, %v24, %v9
    \\e732600038f8 vceqg %v19, %v2, %v6
    \\e792b01030f8 vceqgs %v9, %v2, %v11
    \\e704d00046f8 vceqq %v0, %v20, %v29
    \\e71ad0104af8 vceqqs %v17, %v10, %v29
    \\e7d4d0503cfb vch %v29, %v20, %v13, 3, 5
    \\e7b1700006fb vchb %v11, %v17, %v23
    \\e730c01000fb vchbs %v3, %v0, %v12
    \\e74cc0001cfb vchh %v20, %v28, %v12
    \\e7a2e01016fb vchhs %v10, %v18, %v30
    \\e77140002afb vchf %v23, %v1, %v20
    \\e7cc501022fb vchfs %v12, %v12, %v21
    \\e7a9f00038fb vchg %v26, %v9, %v15
    \\e7e8501034fb vchgs %v14, %v24, %v5
    \\e7c5d00048fb vchq %v28, %v5, %v13
    \\e761201044fb vchqs %v6, %v17, %v2
    \\e7bce080daf9 vchl %v27, %v12, %v30, 13, 8
    \\e72ef0000ef9 vchlb %v18, %v30, %v31
    \\e788301002f9 vchlbs %v8, %v8, %v19
    \\e746d0001af9 vchlh %v20, %v6, %v29
    \\e7d4101018f9 vchlhs %v29, %v4, %v1
    \\e7bed00020f9 vchlf %v11, %v14, %v13
    \\e74c601028f9 vchlfs %v20, %v12, %v6
    \\e72b40003af9 vchlg %v18, %v11, %v20
    \\e7a9901034f9 vchlgs %v10, %v25, %v9
    \\e7c6100046f9 vchlq %v12, %v22, %v17
    \\e7d2701040f9 vchlqs %v13, %v2, %v7
    \\e73d50006082 vfae %v3, %v13, %v5, 6
    \\e700e0f00a82 vfaeb %v16, %v0, %v30, 15
    \\e7f440100082 vfaebs %v15, %v4, %v4
    \\e7fe00600882 vfaezb %v31, %v14, %v0, 4
    \\e7efe0300a82 vfaezbs %v30, %v15, %v30
    \\e77ef0101082 vfaeh %v7, %v14, %v15, 1
    \\e7cda0101a82 vfaehs %v28, %v13, %v26
    \\e72e30b01a82 vfaezh %v18, %v14, %v19, 11
    \\e7dd70301e82 vfaezhs %v29, %v29, %v23
    \\e76840802c82 vfaef %v22, %v24, %v4, 8
    \\e7f1e0102e82 vfaefs %v31, %v17, %v30
    \\e76cd0302482 vfaezf %v6, %v28, %v13, 3
    \\e7ec00302282 vfaezfs %v14, %v12, %v16
    \\e7be6070ba80 vfee %v27, %v14, %v22, 11, 7
    \\e7bff0000c80 vfeeb %v27, %v31, %v15
    \\e77fe0100680 vfeebs %v7, %v31, %v30
    \\e7e2d0200480 vfeezb %v14, %v18, %v13
    \\e7d920300e80 vfeezbs %v29, %v25, %v18
    \\e70740001c80 vfeeh %v16, %v23, %v4
    \\e7aec0101a80 vfeehs %v26, %v14, %v28
    \\e7bc70201a80 vfeezh %v27, %v12, %v23
    \\e70cb0301680 vfeezhs %v0, %v28, %v27
    \\e730c0002480 vfeef %v3, %v16, %v12
    \\e7eb40102280 vfeefs %v14, %v11, %v20
    \\e77a90202280 vfeezf %v7, %v10, %v25
    \\e778a0302c80 vfeezfs %v23, %v24, %v10
    \\e72920001281 vfene %v2, %v9, %v18, 1
    \\e730e0e00c81 vfeneb %v19, %v16, %v14, 14
    \\e7c750100481 vfenebs %v12, %v23, %v5
    \\e70fc0200881 vfenezb %v16, %v15, %v12
    \\e73c00300e81 vfenezbs %v19, %v28, %v16
    \\e74670701281 vfeneh %v4, %v6, %v23, 7
    \\e78120101a81 vfenehs %v24, %v1, %v18
    \\e7d240201c81 vfenezh %v29, %v18, %v4
    \\e71b00301881 vfenezhs %v17, %v11, %v0
    \\e7d5e0a02c81 vfenef %v29, %v21, %v14, 10
    \\e7b210102681 vfenefs %v11, %v18, %v17
    \\e7c5d0202c81 vfenezf %v28, %v21, %v13
    \\e7ff40302e81 vfenezfs %v31, %v31, %v20
    \\e7460030c05c vistr %v4, %v6, 12, 3
    \\e7060000045c vistrb %v0, %v22
    \\e7bb0010085c vistrbs %v27, %v11
    \\e7b500001c5c vistrh %v27, %v21
    \\e7c30010145c vistrhs %v12, %v19
    \\e7e700002c5c vistrf %v30, %v23
    \\e77e00102c5c vistrfs %v23, %v30
    \\e77d9600ad8a vstrc %v23, %v29, %v9, %v26, 6
    \\e783e0f0e28a vstrcb %v8, %v3, %v30, %v14, 15
    \\e7e97010c18a vstrcbs %v14, %v9, %v7, %v28
    \\e74ee0b0b18a vstrczb %v4, %v14, %v14, %v27, 9
    \\e7d7b0309c8a vstrczbs %v29, %v23, %v11, %v9
    \\e7356170df8a vstrch %v19, %v21, %v22, %v29, 7
    \\e7307110a68a vstrchs %v3, %v16, %v23, %v10
    \\e77141b0808a vstrczh %v7, %v1, %v4, %v8, 11
    \\e712c130c58a vstrczhs %v1, %v18, %v12, %v28
    \\e7e312109b8a vstrcf %v30, %v3, %v17, %v25, 1
    \\e794f2107f8a vstrcfs %v25, %v20, %v31, %v23
    \\e7cfb2e01f8a vstrczf %v28, %v31, %v27, %v17, 14
    \\e7830230288a vstrczfs %v24, %v3, %v0, %v2
    \\e7820de0e48b vstrs %v8, %v18, %v0, %v14, 13, 14
    \\e70cf000088b vstrsb %v16, %v12, %v15, %v0
    \\e7c1c020148b vstrszb %v12, %v17, %v12, %v1
    \\e7ab71000c8b vstrsh %v26, %v27, %v7, %v0
    \\e744a120508b vstrszh %v4, %v4, %v10, %v5
    \\e7974200c08b vstrsf %v9, %v7, %v4, %v12
    \\e78b3220938b vstrszf %v8, %v11, %v19, %v25
    \\e706300110e3 vfa %v0, %v6, %v3, 1, 1
    \\e73db00028e3 vfasb %v19, %v13, %v11
    \\e77fb00036e3 vfadb %v7, %v31, %v27
    \\e773000822e3 wfasb %v7, %v3, %v16
    \\e77c300834e3 wfadb %v7, %v28, %v3
    \\e732600842e3 wfaxb %v3, %v2, %v22
    \\e7b100031ee2 vfs %v27, %v17, %v16, 1, 3
    \\e76480002ce2 vfssb %v22, %v20, %v8
    \\e733e0003ee2 vfsdb %v19, %v19, %v30
    \\e724f00824e2 wfssb %v2, %v20, %v15
    \\e7fbd00832e2 wfsdb %v15, %v11, %v29
    \\e7a640084ce2 wfsxb %v26, %v22, %v4
    \\e752800678e7 vfm %v21, %v2, %v8, 7, 6
    \\e78a400028e7 vfmsb %v24, %v10, %v4
    \\e728500038e7 vfmdb %v18, %v8, %v5
    \\e77f000824e7 wfmsb %v7, %v31, %v0
    \\e73d400830e7 wfmdb %v3, %v13, %v4
    \\e77520084ae7 wfmxb %v23, %v5, %v18
    \\e793800710e5 vfd %v9, %v3, %v8, 1, 7
    \\e7fd800024e5 vfdsb %v15, %v29, %v8
    \\e742100034e5 vfddb %v4, %v18, %v1
    \\e7f3000824e5 wfdsb %v15, %v19, %v0
    \\e7c560083ae5 wfddb %v28, %v5, %v22
    \\e7fe90084ae5 wfdxb %v31, %v14, %v25
    \\e78ae201c48f vfma %v8, %v26, %v14, %v12, 1, 2
    \\e7483200978f vfmasb %v4, %v24, %v19, %v25
    \\e71143001d8f vfmadb %v17, %v17, %v4, %v17
    \\e79a12087a8f wfmasb %v25, %v10, %v17, %v7
    \\e781c308188f wfmadb %v24, %v1, %v12, %v1
    \\e7c4a408bf8f wfmaxb %v28, %v20, %v26, %v27
    \\e70fa406f48e vfms %v0, %v31, %v10, %v15, 6, 4
    \\e7b5d200be8e vfmssb %v27, %v21, %v29, %v11
    \\e7f5d300768e vfmsdb %v15, %v21, %v29, %v7
    \\e7b33208628e wfmssb %v11, %v3, %v19, %v6
    \\e71553081b8e wfmsdb %v17, %v5, %v21, %v17
    \\e7449408c08e wfmsxb %v4, %v4, %v9, %v12
    \\e752a105d49f vfnma %v5, %v18, %v10, %v13, 5, 1
    \\e70762002b9f vfnmasb %v16, %v7, %v22, %v18
    \\e7123300159f vfnmadb %v1, %v18, %v3, %v17
    \\e760c208339f wfnmasb %v6, %v0, %v28, %v19
    \\e7b60308f19f wfnmadb %v11, %v6, %v0, %v31
    \\e789e408de9f wfnmaxb %v24, %v25, %v30, %v13
    \\e7abc104979e vfnms %v10, %v27, %v28, %v25, 4, 1
    \\e7fcb200059e vfnmssb %v15, %v28, %v11, %v16
    \\e736f300aa9e vfnmsdb %v19, %v6, %v31, %v10
    \\e72d2208da9e wfnmssb %v18, %v13, %v18, %v13
    \\e7afa308159e wfnmsdb %v10, %v31, %v10, %v17
    \\e754c408639e wfnmsxb %v5, %v4, %v28, %v22
    \\e79f807456e8 vfce %v9, %v31, %v24, 5, 4, 7
    \\e778b00026e8 vfcesb %v7, %v24, %v27
    \\e743700422e8 vfkesb %v4, %v3, %v23
    \\e73d800038e8 vfcedb %v19, %v13, %v8
    \\e7b9d0043ee8 vfkedb %v27, %v25, %v29
    \\e7d8a00824e8 wfcesb %v13, %v24, %v10
    \\e736700c2ae8 wfkesb %v19, %v6, %v23
    \\e7d5900836e8 wfcedb %v13, %v21, %v25
    \\e74be00c3ae8 wfkedb %v20, %v11, %v30
    \\e7a8300848e8 wfcexb %v26, %v8, %v3
    \\e72e600c44e8 wfkexb %v2, %v30, %v6
    \\e7d190102ae8 vfcesbs %v29, %v1, %v25
    \\e761b01424e8 vfkesbs %v6, %v17, %v11
    \\e702d01038e8 vfcedbs %v16, %v2, %v13
    \\e7edf01432e8 vfkedbs %v14, %v13, %v31
    \\e7e220182ee8 wfcesbs %v30, %v18, %v18
    \\e7eaa01c28e8 wfkesbs %v30, %v10, %v10
    \\e7a4001830e8 wfcedbs %v10, %v4, %v0
    \\e7f4201c3ae8 wfkedbs %v31, %v4, %v18
    \\e770701844e8 wfcexbs %v7, %v16, %v7
    \\e771401c4ee8 wfkexbs %v23, %v17, %v20
    \\e703506d2aeb vfch %v16, %v3, %v21, 2, 13, 6
    \\e7c320002ceb vfchsb %v28, %v19, %v2
    \\e72910042aeb vfkhsb %v18, %v9, %v17
    \\e784400034eb vfchdb %v8, %v20, %v4
    \\e700500430eb vfkhdb %v0, %v0, %v5
    \\e7be70082eeb wfchsb %v27, %v30, %v23
    \\e7b9200c28eb wfkhsb %v27, %v9, %v2
    \\e723c00832eb wfchdb %v2, %v3, %v28
    \\e778600c36eb wfkhdb %v7, %v24, %v22
    \\e753c00846eb wfchxb %v5, %v19, %v28
    \\e7c9c00c40eb wfkhxb %v12, %v9, %v12
    \\e78f201026eb vfchsbs %v8, %v31, %v18
    \\e7cb40142aeb vfkhsbs %v28, %v11, %v20
    \\e78900103aeb vfchdbs %v24, %v9, %v16
    \\e70a901436eb vfkhdbs %v0, %v26, %v25
    \\e750201824eb wfchsbs %v5, %v16, %v2
    \\e728601c22eb wfkhsbs %v2, %v8, %v22
    \\e730c0183aeb wfchdbs %v19, %v0, %v28
    \\e728501c34eb wfkhdbs %v2, %v24, %v5
    \\e78c40184ceb wfchxbs %v24, %v28, %v4
    \\e73e901c4aeb wfkhxbs %v19, %v14, %v25
    \\e7beb07240ea vfche %v11, %v14, %v11, 4, 2, 7
    \\e73cf00020ea vfchesb %v3, %v12, %v15
    \\e7cc50042cea vfkhesb %v28, %v28, %v5
    \\e7e920003cea vfchedb %v30, %v25, %v2
    \\e7b230043cea vfkhedb %v27, %v18, %v3
    \\e76f200826ea wfchesb %v6, %v31, %v18
    \\e71a400c2eea wfkhesb %v17, %v26, %v20
    \\e7f340083aea wfchedb %v31, %v3, %v20
    \\e75e300c34ea wfkhedb %v5, %v30, %v3
    \\e7d8000848ea wfchexb %v29, %v8, %v0
    \\e7a7c00c4eea wfkhexb %v26, %v23, %v28
    \\e731b01028ea vfchesbs %v19, %v1, %v11
    \\e73b40142eea vfkhesbs %v19, %v27, %v20
    \\e7ee501030ea vfchedbs %v14, %v14, %v5
    \\e735701438ea vfkhedbs %v19, %v5, %v7
    \\e71fe0182aea wfchesbs %v17, %v15, %v30
    \\e7bee01c24ea wfkhesbs %v11, %v30, %v14
    \\e74e201832ea wfchedbs %v4, %v14, %v18
    \\e7f4d01c34ea wfkhedbs %v15, %v20, %v13
    \\e723301840ea wfchexbs %v2, %v3, %v3
    \\e77e301c48ea wfkhexbs %v23, %v14, %v3
    \\e7f9607df8ee vfmin %v31, %v9, %v6, 15, 13, 7
    \\e726b02022ee vfminsb %v2, %v6, %v27, 2
    \\e7a1605030ee vfmindb %v10, %v1, %v6, 5
    \\e777c0482eee wfminsb %v23, %v23, %v28, 4
    \\e76200783aee wfmindb %v22, %v2, %v16, 7
    \\e778706844ee wfminxb %v7, %v24, %v7, 6
    \\e7d26022ccef vfmax %v29, %v18, %v6, 12, 2, 2
    \\e75b401028ef vfmaxsb %v21, %v11, %v4, 1
    \\e7cc505034ef vfmaxdb %v12, %v28, %v5, 5
    \\e7fa906826ef wfmaxsb %v15, %v26, %v25, 6
    \\e752202838ef wfmaxdb %v21, %v2, %v2, 2
    \\e743802846ef wfmaxxb %v4, %v19, %v24, 2
    \\e7ba00034cce vfsq %v27, %v26, 4, 3
    \\e730000028ce vfsqsb %v19, %v0
    \\e78f000034ce vfsqdb %v8, %v31
    \\e7a3000820ce wfsqsb %v10, %v3
    \\e76f00083cce wfsqdb %v22, %v31
    \\e76f000840ce wfsqxb %v6, %v15
    \\e749005e98cc vfpso %v20, %v9, 9, 14, 5
    \\e72600502ccc vfpsosb %v18, %v22, 5
    \\e77600903ccc vfpsodb %v23, %v22, 9
    \\e7bb003828cc wfpsosb %v27, %v11, 3
    \\e78900a834cc wfpsodb %v8, %v25, 10
    \\e7b8006840cc wfpsoxb %v11, %v8, 6
    \\e7ff000020cc vflcsb %v15, %v15
    \\e720000038cc vflcdb %v18, %v0
    \\e7cc000824cc wflcsb %v12, %v28
    \\e7f6000838cc wflcdb %v31, %v6
    \\e71a000840cc wflcxb %v1, %v10
    \\e75a001028cc vflnsb %v21, %v10
    \\e7ad001038cc vflndb %v26, %v13
    \\e73600182ccc wflnsb %v19, %v22
    \\e726001838cc wflndb %v18, %v6
    \\e7de00184ccc wflnxb %v29, %v30
    \\e7d8002028cc vflpsb %v29, %v8
    \\e70e002038cc vflpdb %v16, %v14
    \\e75b002824cc wflpsb %v5, %v27
    \\e78f002834cc wflpdb %v8, %v31
    \\e7c0002844cc wflpxb %v12, %v16
    \\e76f005218c7 vfi %v22, %v15, 1, 2, 5
    \\e757006824c7 vfisb %v5, %v23, 8, 6
    \\e7da007234c7 vfidb %v13, %v26, 2, 7
    \\e769002920c7 wfisb %v6, %v9, 1, 2
    \\e703006e34c7 wfidb %v0, %v19, 6, 6
    \\e720002d48c7 wfixb %v18, %v0, 13, 2
    \\e785a702404a vftci %v8, %v5, 2672, 4, 2
    \\e79ab080284a vftcisb %v25, %v10, 2824
    \\e77200c0384a vftcidb %v23, %v2, 12
    \\e73e4fa8284a wftcisb %v19, %v14, 1274
    \\e73163883c4a wftcidb %v19, %v17, 1592
    \\e7fba208404a wftcixb %v15, %v11, 2592
    \\e71f000758cb wfc %v17, %v15, 5, 7
    \\e729000028cb wfcsb %v18, %v9
    \\e7be000030cb wfcdb %v11, %v14
    \\e78b00004ccb wfcxb %v24, %v27
    \\e710000614ca wfk %v1, %v16, 1, 6
    \\e7ad00002cca wfksb %v26, %v29
    \\e767000038ca wfkdb %v22, %v7
    \\e76000004cca wfkxb %v22, %v16
    \\e7d9005450c3 vcfps %v13, %v9, 5, 4, 5
    \\e74300c2b8c3 vcdg %v20, %v3, 11, 2, 12
    \\e7a8007534c3 vcdgb %v10, %v24, 5, 7
    \\e7d9004f30c3 wcdgb %v13, %v9, 7, 4
    \\e7b7004524c3 vcefb %v11, %v23, 5, 4
    \\e77200cd24c3 wcefb %v7, %v18, 5, 12
    \\e79f002568c1 vcfpl %v25, %v15, 6, 5, 2
    \\e7a5006ff0c1 vcdlg %v10, %v5, 15, 15, 6
    \\e75d007530c1 vcdlgb %v5, %v13, 5, 7
    \\e72b00ea38c1 wcdlgb %v18, %v11, 2, 14
    \\e7a5005424c1 vcelfb %v10, %v21, 4, 5
    \\e75f003f24c1 wcelfb %v5, %v31, 7, 3
    \\e7a0004324c2 vcsfp %v10, %v16, 2, 3, 4
    \\e79600b940c2 vcgd %v9, %v6, 4, 9, 11
    \\e729004338c2 vcgdb %v18, %v9, 3, 4
    \\e77f00a834c2 wcgdb %v7, %v31, 8, 10
    \\e794002420c2 vcfeb %v9, %v4, 4, 2
    \\e7a5004d24c2 wcfeb %v10, %v21, 5, 4
    \\e7b8004640c0 vclfp %v11, %v8, 4, 6, 4
    \\e7c30039c8c0 vclgd %v28, %v3, 12, 9, 3
    \\e7ea003334c0 vclgdb %v14, %v26, 3, 3
    \\e720009f3cc0 wclgdb %v18, %v16, 15, 9
    \\e71a004428c0 vclfeb %v17, %v10, 4, 4
    \\e73700ad28c0 wclfeb %v19, %v7, 13, 10
    \\e730000268c4 vlde %v19, %v0, 6, 2
    \\e7ff000b10c4 vfll %v15, %v15, 1, 11
    \\e71e00002cc4 vldeb %v17, %v30
    \\e7ee000828c4 wldeb %v30, %v14
    \\e7f1000024c4 vflls %v15, %v17
    \\e767000824c4 wflls %v6, %v23
    \\e74c000834c4 wflld %v4, %v28
    \\e74600bdfcc5 vled %v20, %v22, 15, 13, 11
    \\e7a300233cc5 vflr %v26, %v19, 3, 3, 2
    \\e79b00363cc5 vledb %v25, %v27, 6, 3
    \\e7f1006e38c5 wledb %v31, %v1, 6, 6
    \\e77a008530c5 vflrd %v7, %v10, 5, 8
    \\e7b1001e38c5 wflrd %v27, %v1, 6, 1
    \\e72400af4cc5 wflrx %v18, %v20, 15, 10
    \\e60600033c56 vclfnh %v16, %v22, 3, 3
    \\e6520009205e vclfnl %v5, %v2, 2, 9
    \\e6610003445d vcfn %v6, %v17, 4, 3
    \\e686000ef455 vcnf %v8, %v22, 15, 14
    \\e6fcc0047475 vcrnf %v15, %v28, %v12, 7, 4
    \\e6f000c77a71 vap %v31, %v0, %v16, 119, 12
    \\e6494079e273 vsp %v4, %v9, %v20, 158, 7
    \\e65820e53a78 vmp %v21, %v8, %v18, 83, 14
    \\e6c90071a479 vmsp %v12, %v25, %v0, 26, 7
    \\e63e3052607a vdp %v3, %v14, %v3, 38, 5
    \\e6cb603f987b vrp %v28, %v11, %v6, 249, 3
    \\e65820fc627e vsdp %v5, %v8, %v18, 198, 15
    \\e6c8c03c3472 vsrpr %v12, %v24, %v12, 195, 3
    \\e6c220c20e70 vpkzr %v28, %v18, %v18, 32, 12
    \\e6155f53185b vpsop %v17, %v5, 49, 95, 5
    \\e6ac08e76c59 vsrp %v26, %v28, 118, 8, 14
    \\e660e90b7849 vlip %v22, 59659, 7
    \\e60c20200077 vcp %v12, %v2, 2
    \\e60c0000045f vtp %v28
    \\e60f68c2667f vtz %v31, %v22, 35878
    \\e64500100450 vcvb %r4, %v21, 1
    \\e62300e80452 vcvbg %r2, %v19, 14, 8
    \\e6b10040004e vcvbq %v11, %v1, 4
    \\e64c00b1e058 vcvd %v4, %r12, 30, 11
    \\e60c0021305a vcvdg %v0, %r12, 19, 2
    \\e6e000c9b44a vcvdq %v14, %v16, 155, 12
    \\e66400600051 vclzdp %v6, %v4, 6
    \\e66d00a00c54 vupkzh %v22, %v29, 10
    \\e6570060085c vupkzl %v21, %v7, 6
    \\e6c48000087c vscshp %v28, %v4, %v8
    \\e6fcd070007d vcsph %v15, %v12, %v13, 7
    \\e6aea080b074 vschp %v10, %v14, %v10, 11, 8
    \\e6aa00202274 vschsp %v10, %v10, %v16, 2
    \\e6f080603c74 vschdp %v31, %v16, %v8, 6
    \\e6caa0704674 vschxp %v12, %v26, %v26, 7
    \\3e8c aur 8, 12
    \\2e4c awr 4, 12
    \\3644 axr 4, 4
    \\24c4 hdr 12, 4
    \\3448 her 4, 8
    \\35cc ledr 12, 12
    \\354c lrer 4, 12
    \\2584 lrdr 8, 4
    \\3cc4 mer 12, 4
    \\3c48 mder 4, 8
    \\264c mxr 4, 12
    \\2748 mxdr 4, 8
    \\3f44 sur 4, 4
    \\2fc4 swr 12, 4
    \\3784 sxr 8, 4
    \\7a4cff32 ae 4, 3890(%r12,%r15)
    \\7e489a4f au 4, 2639(%r8,%r9)
    \\6e44656d aw 4, 1389(%r4,%r6)
    \\79c5ee7a ce 12, 3706(%r5,%r14)
    \\7dca1b94 de 12, 2964(%r10,%r1)
    \\7cc9bda5 me 12, 3493(%r9,%r11)
    \\7c82bf77 mde 8, 3959(%r2,%r11)
    \\6744bbfe mxd 4, 3070(%r4,%r11)
    \\7bc7d66a se 12, 1642(%r7,%r13)
    \\7f4b8682 su 4, 1666(%r11,%r8)
    \\6f42acf4 sw 4, 3316(%r2,%r10)
    \\715b77f9 ms %r5, 2041(%r11,%r7)
    \\b369004c cxr 4, 12
    \\b22d00cc dxr 12, 12
    \\b37f0044 fidr 4, 4
    \\b3770048 fier 4, 8
    \\b36700cc fixr 12, 12
    \\b3630044 lcxr 4, 4
    \\b3240044 lder 4, 4
    \\b36600c8 lexr 12, 8
    \\b3610044 lnxr 4, 4
    \\b360008c lpxr 8, 12
    \\b362008c ltxr 8, 12
    \\b3250044 lxdr 4, 4
    \\b3260048 lxer 4, 8
    \\b3370084 meer 8, 4
    \\b24400c4 sqdr 12, 4
    \\b24500c4 sqer 12, 4
    \\b33600c8 sqxr 12, 8
    \\b358004c thder 4, 12
    \\b3590044 thdr 4, 4
    \\b3b5004c cdfr 4, 12
    \\b3c50084 cdgr 8, 4
    \\b3b400cc cefr 12, 12
    \\b3c40088 cegr 8, 8
    \\b3b6004c cxfr 4, 12
    \\b3c60088 cxgr 8, 8
    \\b3b920c4 cfdr 12, 2, 4
    \\b3b82048 cfer 4, 2, 8
    \\b3ba104c cfxr 4, 1, 12
    \\b3c910c8 cgdr 12, 1, 8
    \\b3c8204c cger 4, 2, 12
    \\b3ca1048 cgxr 4, 1, 8
    \\b351108c tbdr 8, 1, 12
    \\b350204c tbedr 4, 2, 12
    \\b33e4084 madr 4, 8, 4
    \\b32ec0c4 maer 12, 12, 4
    \\b33f4048 msdr 4, 4, 8
    \\b32f408c mser 4, 8, 12
    \\b33a408c mayr 4, 8, 12
    \\b3384084 maylr 4, 8, 4
    \\b33c804c mayhr 8, 4, 12
    \\b33b40c4 myr 4, 12, 4
    \\b33d80cc myhr 8, 12, 12
    \\b339c04c mylr 12, 4, 12
    \\ed468b210024 lde 4, 2849(%r6,%r8)
    \\edcfa0ae0025 lxd 12, 174(%r15,%r10)
    \\edc41f940026 lxe 12, 3988(%r4,%r1)
    \\ed4758d40037 mee 4, 2260(%r7,%r5)
    \\ed4a1e340035 sqd 4, 3636(%r10,%r1)
    \\ed47ab3d0034 sqe 4, 2877(%r7,%r10)
    \\edcaea3b403e mad 4, 12, 2619(%r10,%r14)
    \\edcad914402e mae 4, 12, 2324(%r10,%r13)
    \\ed886e25c03f msd 12, 8, 3621(%r8,%r6)
    \\ed86620d802f mse 8, 8, 525(%r6,%r6)
    \\ed46bbac803a may 8, 4, 2988(%r6,%r11)
    \\edc4d963403c mayh 4, 12, 2403(%r4,%r13)
    \\edce3c258038 mayl 8, 12, 3109(%r14,%r3)
    \\ed88752dc03b my 12, 8, 1325(%r8,%r7)
    \\edcd30b6403d myh 4, 12, 182(%r13,%r3)
    \\ed4291794039 myl 4, 4, 377(%r2,%r9)
    \\b3e40084 cdtr 8, 4
    \\b3ec00cc cxtr 12, 12
    \\b3e0004c kdtr 4, 12
    \\b3e800c4 kxtr 12, 4
    \\b3d600c4 ltdtr 12, 4
    \\b3de0048 ltxtr 4, 8
    \\b3f400c8 cedtr 12, 8
    \\b3fc0044 cextr 4, 4
    \\b3e5008c eedtr 8, 12
    \\b3ed004c eextr 4, 12
    \\b3e70084 esdtr 8, 4
    \\b3ef008c esxtr 8, 12
    \\b3f10044 cdgtr 4, 4
    \\b3f900c8 cxgtr 12, 8
    \\b3f300cc cdstr 12, 12
    \\b3fb00c4 cxstr 12, 4
    \\b3f200c4 cdutr 12, 4
    \\b3fa004c cxutr 4, 12
    \\b3e2004c cudtr 4, 12
    \\b3ea00c4 cuxtr 12, 4
    \\b3e11048 cgdtr 4, 1, 8
    \\b3e9104c cgxtr 4, 1, 12
    \\b3e1318c cgdtra 8, 3, 12, 1
    \\b3e91288 cgxtra 8, 1, 8, 2
    \\b94133c4 cfdtr 12, 3, 4, 3
    \\b94931c8 cfxtr 12, 3, 8, 1
    \\b943118c clfdtr 8, 1, 12, 1
    \\b94b118c clfxtr 8, 1, 12, 1
    \\b94213c4 clgdtr 12, 1, 4, 3
    \\b94a134c clgxtr 4, 1, 12, 3
    \\b95113cc cdftr 12, 1, 12, 3
    \\b9592284 cxftr 8, 2, 4, 2
    \\b95323c4 cdlftr 12, 2, 4, 3
    \\b95b22c4 cxlftr 12, 2, 4, 2
    \\b9521244 cdlgtr 4, 1, 4, 2
    \\b95a3384 cxlgtr 8, 3, 4, 3
    \\b3f132cc cdgtra 12, 3, 12, 2
    \\b3f93348 cxgtra 4, 3, 8, 3
    \\b3d7234c fidtr 4, 2, 12, 3
    \\b3df238c fixtr 8, 2, 12, 3
    \\b3d532c4 ledtr 12, 3, 4, 2
    \\b3dd33cc ldxtr 12, 3, 12, 3
    \\b3d401c8 ldetr 12, 8, 1
    \\b3dc014c lxdtr 4, 12, 1
    \\b3e302c8 csdtr 12, 8, 2
    \\b3eb0148 csxtr 4, 8, 1
    \\b3d24048 adtr 4, 8, 4
    \\b3da40cc axtr 12, 12, 4
    \\b3d380c8 sdtr 12, 8, 8
    \\b3db40cc sxtr 12, 12, 4
    \\b3d080c4 mdtr 12, 4, 8
    \\b3d88088 mxtr 8, 8, 8
    \\b3d1808c ddtr 8, 12, 8
    \\b3d9804c dxtr 4, 12, 8
    \\b3d2c348 adtra 4, 8, 12, 3
    \\b3da8384 axtra 8, 4, 8, 3
    \\b3d3c24c sdtra 4, 12, 12, 2
    \\b3db8244 sxtra 4, 4, 8, 2
    \\b3d041c4 mdtra 12, 4, 4, 1
    \\b3d8c248 mxtra 4, 8, 12, 2
    \\b3d1c348 ddtra 4, 8, 12, 3
    \\b3d9c148 dxtra 4, 8, 12, 1
    \\b3f583c4 qadtr 12, 8, 4, 3
    \\b3fd83cc qaxtr 12, 8, 12, 3
    \\b3f74248 rrdtr 4, 4, 8, 2
    \\b3ff8184 rrxtr 8, 8, 4, 1
    \\b3f64048 iedtr 4, 4, 8
    \\b3fe4084 iextr 8, 4, 4
    \\ed8688690050 tdcet 8, 2153(%r6,%r8)
    \\ed8c99e10051 tdget 8, 2529(%r12,%r9)
    \\edcab5e00054 tdcdt 12, 1504(%r10,%r11)
    \\ed8914620055 tdgdt 8, 1122(%r9,%r1)
    \\ed8edbac0058 tdcxt 8, 2988(%r14,%r13)
    \\edc5f1060059 tdgxt 12, 262(%r5,%r15)
    \\edcfcde6c040 sldt 12, 12, 3558(%r15,%r12)
    \\edc61c55c041 srdt 12, 12, 3157(%r6,%r1)
    \\ed8fadfdc048 slxt 12, 8, 3581(%r15,%r10)
    \\ed833536c049 srxt 12, 8, 1334(%r3,%r3)
    \\ed01e206c3ac cpdt 12, 518(2,%r14), 3
    \\ed0ac7c2c3ad cpxt 12, 1986(11,%r12), 3
    \\ed0c9e6782ae cdpt 8, 3687(13,%r9), 2
    \\ed0a5e0642af cxpt 4, 3590(11,%r5), 2
    \\ed0beb0ac2aa cdzt 12, 2826(12,%r14), 2
    \\ed07bf3bc3ab cxzt 12, 3899(8,%r11), 3
    \\ed0ca0a642a8 czdt 4, 166(13,%r10), 2
    \\ed066da741a9 czxt 4, 3495(7,%r6), 1
    \\b9cd00ea chhr %r14, %r10
    \\b9dd008c chlr %r8, %r12
    \\b9cf002e clhhr %r2, %r14
    \\b9df008c clhlr %r8, %r12
    \\b9680026 clzg %r2, %r6
    \\b96900c8 ctzg %r12, %r8
    \\b96d20f6 bdepg %r15, %r6, %r2
    \\b96c8084 bextg %r8, %r4, %r8
    \\b976b00b notr %r0, %r11
    \\b96670c7 notgr %r12, %r7
    \\e308750f8fcd chf %r0, -461553(%r8,%r7)
    \\e34a204124cf clhf %r4, 147521(%r10,%r2)
    \\e3259fc6f7c8 lfhat %r2, -32826(%r5,%r9)
    \\e384ba760c9d llgfat %r8, 51830(%r4,%r11)
    \\e3efc6563d9c llgtat %r14, 251478(%r15,%r12)
    \\e34d5f7d3e4c lgg %r4, 257917(%r13,%r5)
    \\e3ee85e1e048 llgfsg %r14, -129567(%r14,%r8)
    \\e3869d04354d lgsc %r8, 220420(%r6,%r9)
    \\e399aaa98149 stgsc %r9, -517463(%r9,%r10)
    \\e3cfc5125060 lxab %r12, 328978(%r15,%r12)
    \\e305c2185161 llxab %r0, 332312(%r5,%r12)
    \\e38c542be562 lxah %r8, -109525(%r12,%r5)
    \\e3e9c1bc0963 llxah %r14, 37308(%r9,%r12)
    \\e3444101fe64 lxaf %r4, -7935(%r4,%r4)
    \\e35ae6861765 llxaf %r5, 95878(%r10,%r14)
    \\e347fefd3366 lxag %r4, 212733(%r7,%r15)
    \\e3782d02e567 llxag %r7, -107262(%r8,%r2)
    \\e3c322ab3468 lxaq %r12, 213675(%r3,%r2)
    \\e347c6730d69 llxaq %r4, 54899(%r7,%r12)
    \\ec8c17900055 risbgz %r8, %r12, 23, 16
    \\ec3a0caf1559 risbgnz %r3, %r10, 12, 47, 21
    \\c8c6e0febbf8 cal %r12, 254(%r14), 3064(%r11)
    \\c8a7a4095593 calg %r10, 1033(%r10), 1427(%r5)
    \\c84fa19bb831 calgf %r4, 411(%r10), 2097(%r11)
    \\c852f9bca258 csst 2492(%r15), 600(%r10), %r5
    \\c88163081860 ectg 776(%r6), 2144(%r1), %r8
    \\c84057dca3a0 mvcos 2012(%r5), 928(%r10), %r4
    \\c8841e576416 lpd %r8, 3671(%r1), 1046(%r6)
    \\c8c5f982c589 lpdg %r12, 2434(%r15), 1417(%r12)
    \\e679d7816004 lerv %v7, 1921(%r9,%r13)
    \\e68cc04b3804 ldrv %v24, 75(%r12,%r12)
    \\e68d67b6080b sterv %v24, 1974(%r13,%r6)
    \\e671c27d000a stdrv %v7, 637(%r1,%r12)
    \\ec8c99d270f6 crb %r8, %r12, 7, 2514(%r9)
    \\ecbbd16820f6 crbh %r11, %r11, 360(%r13)
    \\ecccf40320f6 crbnle %r12, %r12, 1027(%r15)
    \\ec4ab01b40f6 crbl %r4, %r10, 27(%r11)
    \\ecc8dffd40f6 crbnhe %r12, %r8, 4093(%r13)
    \\ec9cabab60f6 crbne %r9, %r12, 2987(%r10)
    \\eccc4a2b60f6 crblh %r12, %r12, 2603(%r4)
    \\ecb7a4f880f6 crbe %r11, %r7, 1272(%r10)
    \\ec44310780f6 crbnlh %r4, %r4, 263(%r3)
    \\ec7547e4a0f6 crbhe %r7, %r5, 2020(%r4)
    \\ecc8b68ea0f6 crbnl %r12, %r8, 1678(%r11)
    \\ec7eb958c0f6 crble %r7, %r14, 2392(%r11)
    \\ecc8eb18c0f6 crbnh %r12, %r8, 2840(%r14)
    \\ecf7d4a0f0e4 cgrb %r15, %r7, 15, 1184(%r13)
    \\ec8c1a8e20e4 cgrbh %r8, %r12, 2702(%r1)
    \\ec7ac9a020e4 cgrbnle %r7, %r10, 2464(%r12)
    \\ecc846e140e4 cgrbl %r12, %r8, 1761(%r4)
    \\ec74b03840e4 cgrbnhe %r7, %r4, 56(%r11)
    \\ec8cc44c60e4 cgrbne %r8, %r12, 1100(%r12)
    \\ec48b41560e4 cgrblh %r4, %r8, 1045(%r11)
    \\ec88739c80e4 cgrbe %r8, %r8, 924(%r7)
    \\ec5cb11180e4 cgrbnlh %r5, %r12, 273(%r11)
    \\ecc8dc4fa0e4 cgrbhe %r12, %r8, 3151(%r13)
    \\ec695971a0e4 cgrbnl %r6, %r9, 2417(%r5)
    \\ec4870ecc0e4 cgrble %r4, %r8, 236(%r7)
    \\ec04ee29c0e4 cgrbnh %r0, %r4, 3625(%r14)
    \\ec44c9a320f7 clrb %r4, %r4, 2, 2467(%r12)
    \\ece3a67120f7 clrbh %r14, %r3, 1649(%r10)
    \\ec84e2e820f7 clrbnle %r8, %r4, 744(%r14)
    \\ece5432440f7 clrbl %r14, %r5, 804(%r4)
    \\ec84705640f7 clrbnhe %r8, %r4, 86(%r7)
    \\ec802b1760f7 clrbne %r8, %r0, 2839(%r2)
    \\ecc8684f60f7 clrblh %r12, %r8, 2127(%r6)
    \\ec1e94a780f7 clrbe %r1, %r14, 1191(%r9)
    \\ec88af6480f7 clrbnlh %r8, %r8, 3940(%r10)
    \\ec8a326ca0f7 clrbhe %r8, %r10, 620(%r3)
    \\ec481cd7a0f7 clrbnl %r4, %r8, 3287(%r1)
    \\ec66575fc0f7 clrble %r6, %r6, 1887(%r5)
    \\ecc8a1e0c0f7 clrbnh %r12, %r8, 480(%r10)
    \\ec0cc5aa10e5 clgrb %r0, %r12, 1, 1450(%r12)
    \\ecccb0bb20e5 clgrbh %r12, %r12, 187(%r11)
    \\ec302c6420e5 clgrbnle %r3, %r0, 3172(%r2)
    \\ecccd64240e5 clgrbl %r12, %r12, 1602(%r13)
    \\ec1f864840e5 clgrbnhe %r1, %r15, 1608(%r8)
    \\ecc4afe060e5 clgrbne %r12, %r4, 4064(%r10)
    \\ec427a2060e5 clgrblh %r4, %r2, 2592(%r7)
    \\ec8455a880e5 clgrbe %r8, %r4, 1448(%r5)
    \\ecc5344080e5 clgrbnlh %r12, %r5, 1088(%r3)
    \\ec48bfb7a0e5 clgrbhe %r4, %r8, 4023(%r11)
    \\ec8c8c0ca0e5 clgrbnl %r8, %r12, 3084(%r8)
    \\ec48d6bfc0e5 clgrble %r4, %r8, 1727(%r13)
    \\ec146becc0e5 clgrbnh %r1, %r4, 3052(%r6)
    \\ec85ed6b42fe cib %r8, 66, 5, 3435(%r14)
    \\ec5275318dfe cibh %r5, -115, 1329(%r7)
    \\ec4275ae36fe cibnle %r4, 54, 1454(%r7)
    \\ece4d4edeffe cibl %r14, -17, 1261(%r13)
    \\ec84cc10f5fe cibnhe %r8, -11, 3088(%r12)
    \\ec3662f1b8fe cibne %r3, -72, 753(%r6)
    \\ec46223b63fe ciblh %r4, 99, 571(%r2)
    \\ec78c63610fe cibe %r7, 16, 1590(%r12)
    \\ecc89d22edfe cibnlh %r12, -19, 3362(%r9)
    \\ec1a3a3b51fe cibhe %r1, 81, 2619(%r3)
    \\ec4a4bd661fe cibnl %r4, 97, 3030(%r4)
    \\ecfcc918bafe cible %r15, -70, 2328(%r12)
    \\ec8c278914fe cibnh %r8, 20, 1929(%r2)
    \\ec632efaa9fc cgib %r6, -87, 3, 3834(%r2)
    \\ec82b880e8fc cgibh %r8, -24, 2176(%r11)
    \\ec229debf4fc cgibnle %r2, -12, 3563(%r9)
    \\ec446bf8ccfc cgibl %r4, -52, 3064(%r6)
    \\ecd47f85eefc cgibnhe %r13, -18, 3973(%r7)
    \\ec46600becfc cgibne %r4, -20, 11(%r6)
    \\ec769c131afc cgiblh %r7, 26, 3091(%r9)
    \\ec48a3abd0fc cgibe %r4, -48, 939(%r10)
    \\eca82ea8c1fc cgibnlh %r10, -63, 3752(%r2)
    \\ec8ae37115fc cgibhe %r8, 21, 881(%r14)
    \\ec7ad8c40afc cgibnl %r7, 10, 2244(%r13)
    \\ec8c8da83efc cgible %r8, 62, 3496(%r8)
    \\ec7c33eebefc cgibnh %r7, -66, 1006(%r3)
    \\ec478b66f7ff clib %r4, 247, 7, 2918(%r8)
    \\eca2d11bebff clibh %r10, 235, 283(%r13)
    \\ecc2e926a2ff clibnle %r12, 162, 2342(%r14)
    \\ec84318e78ff clibl %r8, 120, 398(%r3)
    \\ec84fb92e6ff clibnhe %r8, 230, 2962(%r15)
    \\ecc6fb77bbff clibne %r12, 187, 2935(%r15)
    \\ec468de87dff cliblh %r4, 125, 3560(%r8)
    \\ec782a097aff clibe %r7, 122, 2569(%r2)
    \\ecc8f60ca7ff clibnlh %r12, 167, 1548(%r15)
    \\ec6a400f5dff clibhe %r6, 93, 15(%r4)
    \\ec8a1de06aff clibnl %r8, 106, 3552(%r1)
    \\ec3cc37a50ff clible %r3, 80, 890(%r12)
    \\eccc4bd74fff clibnh %r12, 79, 3031(%r4)
    \\ec7394f0c3fd clgib %r7, 195, 3, 1264(%r9)
    \\ec4234b877fd clgibh %r4, 119, 1208(%r3)
    \\ec125fd51bfd clgibnle %r1, 27, 4053(%r5)
    \\ecc43e18f0fd clgibl %r12, 240, 3608(%r3)
    \\ecb4b6ef80fd clgibnhe %r11, 128, 1775(%r11)
    \\ecc65a4340fd clgibne %r12, 64, 2627(%r5)
    \\ec46e15d74fd clgiblh %r4, 116, 349(%r14)
    \\ec88a18d26fd clgibe %r8, 38, 397(%r10)
    \\ecc8b56d20fd clgibnlh %r12, 32, 1389(%r11)
    \\eccab6f1defd clgibhe %r12, 222, 1777(%r11)
    \\ec7abafc59fd clgibnl %r7, 89, 2812(%r11)
    \\ec4c216499fd clgible %r4, 153, 356(%r2)
    \\ec3c238254fd clgibnh %r3, 84, 898(%r2)
    \\e3255f22cd47 bic 2, -205022(%r5,%r5)
    \\e3f228082b47 bi 178184(%r2,%r2)
    \\e312c9b65f47 bio 391606(%r2,%r12)
    \\e32aee410a47 bih 44609(%r10,%r14)
    \\e326ff418d47 bip -467135(%r6,%r15)
    \\e33c48998c47 binle -472935(%r12,%r4)
    \\e34e74c8d047 bil -195384(%r14,%r7)
    \\e34bf83d3f47 bim 260157(%r11,%r15)
    \\e35a9c99b247 binhe -316263(%r10,%r9)
    \\e36764abb747 bilh -297813(%r7,%r6)
    \\e3767684b247 bine -317820(%r6,%r7)
    \\e372423e6547 binz 414270(%r2,%r4)
    \\e38d3c1d4947 bie 302109(%r13,%r3)
    \\e38bd473cd47 biz -207757(%r11,%r13)
    \\e39c998fcc47 binlh -210545(%r12,%r9)
    \\e3afde696f47 bihe 458345(%r15,%r13)
    \\e3bf6888c747 binl -231288(%r15,%r6)
    \\e3baf79fba47 binm -284769(%r10,%r15)
    \\e3c882517e47 bile 516689(%r8,%r8)
    \\e3d8b5de7a47 binh 501214(%r8,%r11)
    \\e3d6fafe3047 binp 199422(%r6,%r15)
    \\e3e779c6ad47 bino -337466(%r7,%r7)
    \\c71052680000 bpp 1, 0, 616(%r5)
    \\b240007d bakr %r7, %r13
    \\b25a00cc bsa %r12, %r12
    \\b258007e bsg %r7, %r14
    \\b26300c8 cmpsc %r12, %r8
    \\b2500088 csp %r8, %r8
    \\b98a0044 cspg %r4, %r4
    \\b2e400e8 ecctr %r14, %r8
    \\b2ed0048 ecpga %r4, %r8
    \\b2e500e2 epctr %r14, %r2
    \\b2490044 ereg %r4, %r4
    \\b90e00da eregg %r13, %r10
    \\b24a0044 esta %r4, %r4
    \\b9ac0091 irbm %r9, %r1
    \\b22300c4 ivsk %r12, %r4
    \\b25400e4 mvpg %r14, %r4
    \\b9af00cc pfmf %r12, %r12
    \\b22e004c pgin %r4, %r12
    \\b22f00c8 pgout %r12, %r8
    \\b93c0084 ppno %r8, %r4
    \\b93c00c4 prno %r12, %r4
    \\b2280086 pt %r8, %r6
    \\b99e004c pti %r4, %r12
    \\b9ae003e rrbm %r3, %r14
    \\b2e0008c scctr %r8, %r12
    \\b2e1001f spctr %r1, %r15
    \\b9380048 sortl %r4, %r8
    \\b92500b5 sturg %r11, %r5
    \\b24c00c8 tar 12, 8
    \\b22c0081 tb %r8, %r1
    \\b9a10044 tpei %r4, %r4
    \\b2a500a5 tre %r10, %r5
    \\b93a0084 kdsa %r8, %r4
    \\b22b4066 sske %r6, %r6, 4
    \\b9bf00c8 trte %r12, %r8
    \\b9bd302c trtre %r2, %r12, 3
    \\b2e86088 ppa %r8, %r8, 6
    \\b2fa0058 niai 5, 8
    \\b2ec00c0 etnd %r12
    \\b99d0020 esea %r2
    \\b2470080 msta %r8
    \\b9a20080 ptf %r8
    \\b3850080 sfasr %r8
    \\b99f0080 ssair %r8
    \\b939804c dfltcc %r4, %r12, %r8
    \\b221461a ipte %r1, %r10, %r4, 6
    \\b98f808c crdte %r8, %r8, %r12
    \\b98e482c idte %r2, %r4, %r12, 8
    \\b98b4044 rdp %r4, %r4, %r4
    \\b9aadae8 lptea %r14, %r13, %r8, 10
    \\b1cdcaf7 lra %r12, 2807(%r13,%r12)
    \\e3144e75a003 lrag %r1, -389515(%r4,%r4)
    \\e34229da3d13 lray %r4, 252378(%r2,%r2)
    \\83b3111a diag %r11, %r3, 282(%r1)
    \\eb4cb0030716 pfcr %r4, %r12, 28675(%r11)
    \\b21abafb cfc 2811(%r11)
    \\b2004109 lbear 265(%r4)
    \\b2844bb6 lcctl 2998(%r4)
    \\b2bd5615 lfas 1557(%r5)
    \\b2853011 lpctl 17(%r3)
    \\b2808d1e lpp 3358(%r8)
    \\b287e973 lsctl 2419(%r14)
    \\b218bf24 pc 3876(%r11)
    \\b28e73c6 qctri 966(%r7)
    \\b28f3394 qpaci 916(%r3)
    \\b286c775 qsi 1909(%r12)
    \\b277addd rp 3549(%r10)
    \\b214b6c8 sie 1736(%r11)
    \\b2746289 siga 649(%r6)
    \\b201a792 stbear 1938(%r10)
    \\b236e92f tpi 2351(%r14)
    \\b2ff7220 trap4 544(%r7)
    \\b93b0000 nnpa
    \\b2480000 palb
    \\b9280000 pckmo
    \\010a pfpo
    \\b23b0000 rchp
    \\b2370000 sal
    \\b23c0000 schm
    \\010b tam
    \\0440 spm %r4
    \\eff5f0b89bf6 lmd %r15, %r5, 184(%r15), 3062(%r9)
    \\ee84e1adb96c plo %r8, 429(%r14), %r4, 2412(%r11)
    \\d9a7fed9aad2 mvck 3801(%r10,%r15), 2770(%r10), %r7
    \\daf8aace6851 mvcp 2766(%r15,%r10), 2129(%r6), %r8
    \\db537be6964b mvcs 3046(%r5,%r7), 1611(%r9), %r3
    \\e9b7d047ba00 pka 71(%r13), 2560(184,%r11)
    \\e1334e453960 pku 3653(%r4), 2400(52,%r3)
    \\e2f4a861dc55 unpku 2145(245,%r10), 3157(%r13)
    \\f0a5e0c57fc0 srp 197(11,%r14), 4032(%r7), 5
    \\eb702b3e00c0 tp 2878(8,%r2)
    \\e71200765800 .insn vri,0xe74a00000000,%v17,%v2,7,5,6
    \\e71230654800 .insn vrr,0xe7f300000000,%v17,%v2,%v3,4,5,6
    \\e71230054000 .insn vrs,0xe73000000000,%r1,%v2,5(%r3),4
    \\e71430054c00 .insn vrv,0xe71300000000,%v17,5(%v20,%r3),4
    \\e71230054800 .insn vrx,0xe70600000000,%v17,5(%r2,%r3),4
    \\e60430051100 .insn vsi,0xe63400000000,%v17,5(%r3),4
    \\ec163005fb00 .insn ris,0xecfe00000000,%r1,-5,6,5(%r3)
    \\ec1230056000 .insn rrs,0xecf600000000,%r1,%r2,6,5(%r3)
    \\ec1230050000 .insn rse,0xec0600000000,%r1,%r2,5(%r3)
    \\84120000 .insn rsi,0x84000000,%r1,%r2,0
    \\ec1200000000 .insn rie,0xec4400000000,%r1,%r2,0
    \\ed1230050000 .insn rxe,0xed0400000000,%f1,5(%r2,%r3)
    \\ed2230051000 .insn rxf,0xed1e00000000,%f1,%f2,5(%r2,%r3)
    \\92073005 .insn si,0x92000000,5(%r3),7
    \\92f93005 .insn si,0x92000000,5(%r3),-7
    \\e54430050007 .insn sil,0xe54400000000,5(%r3),7
    \\eb0730050052 .insn siy,0xeb0000000052,5(%r3),7
    \\d22530054006 .insn ss,0xd20000000000,5(%r2,%r3),6(%r4),%r5
    \\e50e30054006 .insn sse,0xe50e00000000,5(%r3),6(%r4)
    \\c85030054006 .insn ssf,0xc80000000000,5(%r3),6(%r4),%r5
    \\e73000000006 vl %f3, 0
    \\e73020080006 vl 3, 8(%r2)
    \\e7f120000862 vlvgp %v31, %r1, %r2
    \\eb1a2005002b clgtnl %r1, 5(%r2)
    \\ec1000016070 cgitne %r1, 1
    \\b973c012 clrtnh %r1, %r2
    \\a7040000 jnop 0
    \\c00400000000 jgnop 0
    \\c0190000004d lfi %r1, 77
    \\a51f004d llghi %r1, 77
;
