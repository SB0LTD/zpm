//! Known encodings of PowerPC for vectors_test.sig: nearly all that powerpc_table.sig has. Plain data; the
//! bytes were checked against another assembler.

pub const known =
    \\13b78980 vaddcuw 29, 23, 17
    \\110b000a vaddfp 8, 11, 0
    \\12bd2b00 vaddsbs 21, 29, 5
    \\12a2c340 vaddshs 21, 2, 24
    \\115cdb80 vaddsws 10, 28, 27
    \\114a7a00 vaddubs 10, 10, 15
    \\10674240 vadduhs 3, 7, 8
    \\10983280 vadduws 4, 24, 6
    \\124d7100 vadduqm 18, 13, 14
    \\13458940 vaddcuq 26, 5, 17
    \\11b98d00 vsubuqm 13, 25, 17
    \\12a26540 vsubcuq 21, 2, 12
    \\101a1d80 vsubcuw 0, 26, 3
    \\131f404a vsubfp 24, 31, 8
    \\102fdf00 vsubsbs 1, 15, 27
    \\10e03f40 vsubshs 7, 0, 7
    \\118caf80 vsubsws 12, 12, 21
    \\10054600 vsububs 0, 5, 8
    \\1025fe40 vsubuhs 1, 5, 31
    \\119a2680 vsubuws 12, 26, 4
    \\132c2f88 vsumsws 25, 12, 5
    \\112b1688 vsum2sws 9, 11, 2
    \\10714f08 vsum4sbs 3, 17, 9
    \\12223e48 vsum4shs 17, 2, 7
    \\132f5608 vsum4ubs 25, 15, 10
    \\10572d02 vavgsb 2, 23, 5
    \\12c7bd42 vavgsh 22, 7, 23
    \\138dcd82 vavgsw 28, 13, 25
    \\1181c402 vavgub 12, 1, 24
    \\12a0dc42 vavguh 21, 0, 27
    \\10ed7482 vavguw 7, 13, 14
    \\1391a102 vmaxsb 28, 17, 20
    \\10b39142 vmaxsh 5, 19, 18
    \\10c30982 vmaxsw 6, 3, 1
    \\131bf9c2 vmaxsd 24, 27, 31
    \\12cf2002 vmaxub 22, 15, 4
    \\136e3042 vmaxuh 27, 14, 6
    \\1337b882 vmaxuw 25, 23, 23
    \\111250c2 vmaxud 8, 18, 10
    \\12011b02 vminsb 16, 1, 3
    \\11705342 vminsh 11, 16, 10
    \\10e90382 vminsw 7, 9, 0
    \\1063e3c2 vminsd 3, 3, 28
    \\11b89202 vminub 13, 24, 18
    \\10169242 vminuh 0, 22, 18
    \\113e8a82 vminuw 9, 30, 17
    \\110592c2 vminud 8, 5, 18
    \\10e4d208 vmuleub 7, 4, 26
    \\1389c248 vmuleuh 28, 9, 24
    \\1151fa88 vmuleuw 10, 17, 31
    \\12c61ac8 vmuleud 22, 6, 3
    \\12285b08 vmulesb 17, 8, 11
    \\10aa7348 vmulesh 5, 10, 14
    \\100c5b88 vmulesw 0, 12, 11
    \\13ddc3c8 vmulesd 30, 29, 24
    \\10abf008 vmuloub 5, 11, 30
    \\12040848 vmulouh 16, 4, 1
    \\13732088 vmulouw 27, 19, 4
    \\126470c8 vmuloud 19, 4, 14
    \\11063108 vmulosb 8, 6, 6
    \\13fd1948 vmulosh 31, 29, 3
    \\13e30988 vmulosw 31, 3, 1
    \\12efe9c8 vmulosd 23, 15, 29
    \\11d7f889 vmuluwm 14, 23, 31
    \\11e229c9 vmulld 15, 2, 5
    \\107ad389 vmulhsw 3, 26, 26
    \\10856289 vmulhuw 4, 5, 12
    \\104b2bc9 vmulhsd 2, 11, 5
    \\1081b2c9 vmulhud 4, 1, 22
    \\13de098b vdivsw 30, 30, 1
    \\1095288b vdivuw 4, 21, 5
    \\1280e9cb vdivsd 20, 0, 29
    \\1389c0cb vdivud 28, 9, 24
    \\13c8310b vdivsq 30, 8, 6
    \\12cee00b vdivuq 22, 14, 28
    \\110c738b vdivesw 8, 12, 14
    \\10c71a8b vdiveuw 6, 7, 3
    \\10e42bcb vdivesd 7, 4, 5
    \\12e60acb vdiveud 23, 6, 1
    \\13acbb0b vdivesq 29, 12, 23
    \\10af020b vdiveuq 5, 15, 0
    \\120c078b vmodsw 16, 12, 0
    \\13900e8b vmoduw 28, 16, 1
    \\10da1fcb vmodsd 6, 26, 3
    \\121ea6cb vmodud 16, 30, 20
    \\11c38f0b vmodsq 14, 3, 17
    \\1113160b vmoduq 8, 19, 2
    \\1176c804 vrlb 11, 22, 25
    \\10133044 vrlh 0, 19, 6
    \\1034e005 vrlq 1, 20, 28
    \\11faa145 vrlqnm 15, 26, 20
    \\13f6c845 vrlqmi 31, 22, 25
    \\136d2885 vrlwmi 27, 13, 5
    \\1233e985 vrlwnm 17, 19, 29
    \\13bde0c5 vrldmi 29, 29, 28
    \\130ba9c5 vrldnm 24, 11, 21
    \\1323a1c4 vsl 25, 3, 20
    \\10aaa2c4 vsr 5, 10, 20
    \\102c6c0c vslo 1, 12, 13
    \\12e82c4c vsro 23, 8, 5
    \\12bcc744 vslv 21, 28, 24
    \\11b52704 vsrv 13, 21, 4
    \\103af105 vslq 1, 26, 30
    \\11d43205 vsrq 14, 20, 6
    \\13a09305 vsraq 29, 0, 18
    \\11a47304 vsrab 13, 4, 14
    \\10141344 vsrah 0, 20, 2
    \\10a9abc4 vsrad 5, 9, 21
    \\1146c80c vmrghb 10, 6, 25
    \\1338404c vmrghh 25, 24, 8
    \\12d6890c vmrglb 22, 22, 17
    \\1194c14c vmrglh 12, 20, 24
    \\116b578c vmrgew 11, 11, 10
    \\10130e8c vmrgow 0, 19, 1
    \\123ed80e vpkuhum 17, 30, 27
    \\10b1904e vpkuwum 5, 17, 18
    \\113cf08e vpkuhus 9, 28, 30
    \\11cba8ce vpkuwus 14, 11, 21
    \\1136190e vpkshus 9, 22, 3
    \\1236094e vpkswus 17, 22, 1
    \\1166e98e vpkshss 11, 6, 29
    \\111569ce vpkswss 8, 21, 13
    \\111b6b0e vpkpx 8, 27, 13
    \\119b044e vpkudum 12, 27, 0
    \\1076fcce vpkudus 3, 22, 31
    \\12e3bd4e vpksdus 23, 3, 23
    \\133dddce vpksdss 25, 29, 27
    \\1186540a vmaxfp 12, 6, 10
    \\10b6844a vminfp 5, 22, 16
    \\11fe5d4c vbpermq 15, 30, 11
    \\101575cc vbpermd 0, 21, 14
    \\11611e84 veqv 11, 1, 3
    \\11959584 vnand 12, 21, 18
    \\11159c08 vpmsumb 8, 21, 19
    \\13222448 vpmsumh 25, 2, 4
    \\132fec03 vabsdub 25, 15, 29
    \\13a2a443 vabsduh 29, 2, 20
    \\11696483 vabsduw 11, 9, 12
    \\1309c241 vmul10euq 24, 9, 24
    \\10594041 vmul10ecuq 2, 25, 8
    \\125af54d vcfuged 18, 26, 30
    \\1166fdcd vpdepd 11, 6, 31
    \\1210bd8d vpextd 16, 16, 23
    \\12c06784 vclzdm 22, 0, 12
    \\107d9fc4 vctzdm 3, 29, 19
    \\10cd0006 vcmpequb 6, 13, 0
    \\119d3c06 vcmpequb. 12, 29, 7
    \\12139046 vcmpequh 16, 19, 18
    \\11c05c46 vcmpequh. 14, 0, 11
    \\1351b886 vcmpequw 26, 17, 23
    \\12d45486 vcmpequw. 22, 20, 10
    \\102868c7 vcmpequd 1, 8, 13
    \\10a36cc7 vcmpequd. 5, 3, 13
    \\1030e306 vcmpgtsb 1, 16, 28
    \\12d62706 vcmpgtsb. 22, 22, 4
    \\10dadb46 vcmpgtsh 6, 26, 27
    \\11637f46 vcmpgtsh. 11, 3, 15
    \\113abb86 vcmpgtsw 9, 26, 23
    \\1196d786 vcmpgtsw. 12, 22, 26
    \\104aa3c7 vcmpgtsd 2, 10, 20
    \\123d97c7 vcmpgtsd. 17, 29, 18
    \\125bda06 vcmpgtub 18, 27, 27
    \\10c3b606 vcmpgtub. 6, 3, 22
    \\11da8246 vcmpgtuh 14, 26, 16
    \\12fcbe46 vcmpgtuh. 23, 28, 23
    \\109a5a86 vcmpgtuw 4, 26, 11
    \\1087a686 vcmpgtuw. 4, 7, 20
    \\137f0ac7 vcmpgtud 27, 31, 1
    \\127b2ec7 vcmpgtud. 19, 27, 5
    \\13106007 vcmpneb 24, 16, 12
    \\13ca0c07 vcmpneb. 30, 10, 1
    \\11f20047 vcmpneh 15, 18, 0
    \\10e06447 vcmpneh. 7, 0, 12
    \\1386c087 vcmpnew 28, 6, 24
    \\122b2487 vcmpnew. 17, 11, 4
    \\1269d107 vcmpnezb 19, 9, 26
    \\116c9d07 vcmpnezb. 11, 12, 19
    \\13d2f147 vcmpnezh 30, 18, 30
    \\129d1d47 vcmpnezh. 20, 29, 3
    \\13c52987 vcmpnezw 30, 5, 5
    \\13552587 vcmpnezw. 26, 21, 4
    \\13ca48c6 vcmpeqfp 30, 10, 9
    \\13fafcc6 vcmpeqfp. 31, 26, 31
    \\10e091c6 vcmpgefp 7, 0, 18
    \\138585c6 vcmpgefp. 28, 5, 16
    \\115102c6 vcmpgtfp 10, 17, 0
    \\12bcbec6 vcmpgtfp. 21, 28, 23
    \\128b53c6 vcmpbfp 20, 11, 10
    \\1294afc6 vcmpbfp. 20, 20, 21
    \\13c5a1c7 vcmpequq 30, 5, 20
    \\124685c7 vcmpequq. 18, 6, 16
    \\1263cb87 vcmpgtsq 19, 3, 25
    \\13c49f87 vcmpgtsq. 30, 4, 19
    \\134ee287 vcmpgtuq 26, 14, 28
    \\1258e687 vcmpgtuq. 18, 24, 28
    \\100d5141 vcmpsq 0, 13, 10
    \\10842901 vcmpuq 1, 4, 5
    \\10b207bc vaddeuqm 5, 18, 0, 30
    \\1243e2bd vaddecuq 18, 3, 28, 10
    \\114589be vsubeuqm 10, 5, 17, 6
    \\10ea85ff vsubecuq 7, 10, 16, 23
    \\120e6320 vmhaddshs 16, 14, 12, 12
    \\13ecd461 vmhraddshs 31, 12, 26, 17
    \\13afc962 vmladduhm 29, 15, 25, 5
    \\12114ae3 vmsumudm 16, 17, 9, 11
    \\10384764 vmsumubm 1, 24, 8, 29
    \\13e73625 vmsummbm 31, 7, 6, 24
    \\133543a6 vmsumuhm 25, 21, 8, 14
    \\12afb167 vmsumuhs 21, 15, 22, 5
    \\10c505e8 vmsumshm 6, 5, 0, 23
    \\13b77729 vmsumshs 29, 23, 14, 28
    \\101c856d vpermxor 0, 28, 16, 21
    \\115724bb vpermr 10, 23, 4, 18
    \\11b15657 vmsumcud 13, 17, 10, 25
    \\10e14bee vmaddfp 7, 1, 15, 9
    \\102bc92f vnmsubfp 1, 11, 4, 25
    \\111a8fb0 maddhd 8, 26, 17, 30
    \\109a4c71 maddhdu 4, 26, 9, 17
    \\10c94fb3 maddld 6, 9, 9, 30
    \\1200b856 vsldbi 16, 0, 23, 1
    \\124702d6 vsrdbi 18, 7, 0, 3
    \\13cb520c vspltb 30, 10, 11
    \\1222624c vsplth 17, 12, 2
    \\12a10d04 vnot 21, 1
    \\11ec2b0a vcfux 15, 5, 12
    \\1000cb4a vcfsx 0, 25, 0
    \\13c30b8a vctuxs 30, 1, 3
    \\11939bca vctsxs 12, 19, 19
    \\1080da0e vupkhsb 4, 27
    \\11a06a4e vupkhsh 13, 13
    \\10a0328e vupklsb 5, 6
    \\10a06ace vupklsh 5, 13
    \\1280134e vupkhpx 20, 2
    \\13a05bce vupklpx 29, 11
    \\1220b64e vupkhsw 17, 22
    \\10c08ece vupklsw 6, 17
    \\12004a0a vrfin 16, 9
    \\1060124a vrfiz 3, 2
    \\12e02a8a vrfip 23, 5
    \\1120aaca vrfim 9, 21
    \\1020810a vrefp 1, 16
    \\11e0594a vrsqrtefp 15, 11
    \\1020198a vexptefp 1, 3
    \\136001ca vlogefp 27, 0
    \\12c02702 vclzb 22, 4
    \\11006742 vclzh 8, 12
    \\1120ef82 vclzw 9, 29
    \\13a0a7c2 vclzd 29, 20
    \\1380ff03 vpopcntb 28, 31
    \\11c06743 vpopcnth 14, 12
    \\13c08f83 vpopcntw 30, 17
    \\13801fc3 vpopcntd 28, 3
    \\13c06d0c vgbbd 30, 13
    \\113ce602 vctzb 9, 28
    \\115df602 vctzh 10, 30
    \\10fede02 vctzw 7, 27
    \\12ff5e02 vctzd 23, 11
    \\12a6ee02 vnegw 21, 29
    \\10c71602 vnegd 6, 2
    \\11082602 vprtybw 8, 4
    \\12e92602 vprtybd 23, 4
    \\120a8602 vprtybq 16, 16
    \\10f08e02 vextsb2w 7, 17
    \\1391d602 vextsh2w 28, 26
    \\11b8ce02 vextsb2d 13, 25
    \\11b99602 vextsh2d 13, 18
    \\133aa602 vextsw2d 25, 20
    \\12db4e02 vextsd2q 22, 9
    \\11802602 vclzlsbb 12, 4
    \\10411e02 vctzlsbb 2, 3
    \\12ae220d vextractub 21, 4, 14
    \\1340ba4d vextractuh 26, 23, 0
    \\12ae5a8d vextractuw 21, 11, 14
    \\12011acd vextractd 16, 3, 1
    \\1207eb0d vinsertb 16, 29, 7
    \\102c8b4d vinserth 1, 17, 12
    \\106d6b8d vinsertw 3, 13, 13
    \\10c1a3cd vinsertd 6, 20, 1
    \\1327d60d vextublx 25, 7, 26
    \\10b2b64d vextuhlx 5, 18, 22
    \\11e1f68d vextuwlx 15, 1, 30
    \\115a5f0d vextubrx 10, 26, 11
    \\1077df4d vextuhrx 3, 23, 27
    \\1336978d vextuwrx 25, 22, 18
    \\103a0201 vmul10uq 1, 26
    \\12be0001 vmul10cuq 21, 30
    \\10343e82 vshasigmaw 1, 20, 0, 7
    \\10f8e6c2 vshasigmad 7, 24, 1, 12
    \\1096d18d vclrlb 4, 22, 26
    \\13ccb9cd vclrrb 30, 12, 23
    \\13057ccc vgnb 24, 15, 5
    \\10e0900d vstribl 7, 18
    \\1080dc0d vstribl. 4, 27
    \\1261980d vstribr 19, 19
    \\13a1640d vstribr. 29, 12
    \\1302680d vstrihl 24, 13
    \\1282dc0d vstrihl. 20, 27
    \\12e3a80d vstrihr 23, 21
    \\11631c0d vstrihr. 11, 3
    \\10801e42 vexpandbm 4, 3
    \\1388ae42 vextractbm 28, 21
    \\11903642 mtvsrbm 12, 6
    \\11d94642 vcntmbb 14, 8, 1
    \\11e1b642 vexpandhm 15, 22
    \\10695642 vextracthm 3, 10
    \\12513e42 mtvsrhm 18, 7
    \\111a0642 vcntmbh 8, 0, 0
    \\11a27642 vexpandwm 13, 14
    \\132a7642 vextractwm 25, 14
    \\10729e42 mtvsrwm 3, 19
    \\10dcc642 vcntmbw 6, 24, 0
    \\12237e42 vexpanddm 17, 15
    \\138b7642 vextractdm 28, 14
    \\1173be42 mtvsrdm 11, 23
    \\12fe8e42 vcntmbd 23, 17, 0
    \\1004a642 vexpandqm 0, 20
    \\126c2e42 vextractqm 19, 5
    \\10143e42 mtvsrqm 0, 7
    \\10ca9b98 vextdubvlx 6, 10, 19, 14
    \\103dbf59 vextdubvrx 1, 29, 23, 29
    \\10d87a5a vextduhvlx 6, 24, 15, 9
    \\128020db vextduhvrx 20, 0, 4, 3
    \\1003355c vextduwvlx 0, 3, 6, 21
    \\10b511dd vextduwvrx 5, 21, 2, 7
    \\106a1e5e vextddvlx 3, 10, 3, 25
    \\11b003df vextddvrx 13, 16, 0, 15
    \\106a7a0f vinsblx 3, 10, 15
    \\119c2a4f vinshlx 12, 28, 5
    \\102dfa8f vinswlx 1, 13, 31
    \\129b2acf vinsdlx 20, 27, 5
    \\10322b0f vinsbrx 1, 18, 5
    \\10202b4f vinshrx 1, 0, 5
    \\1214c38f vinswrx 16, 20, 24
    \\11f823cf vinsdrx 15, 24, 4
    \\1027c00f vinsbvlx 1, 7, 24
    \\1147304f vinshvlx 10, 7, 6
    \\1144788f vinswvlx 10, 4, 15
    \\1183a90f vinsbvrx 12, 3, 21
    \\108cf14f vinshvrx 4, 12, 30
    \\100db18f vinswvrx 0, 13, 22
    \\126fa8cf vinsw 19, 21, 15
    \\1342b9cf vinsd 26, 23, 2
    \\12c6ae01 bcdadd. 22, 6, 21, 1
    \\11734641 bcdsub. 11, 19, 8, 1
    \\113feec1 bcds. 9, 31, 29, 1
    \\11a927c1 bcdsr. 13, 9, 4, 1
    \\13e15481 bcdus. 31, 1, 10
    \\10d80b41 bcdcpsgn. 6, 24, 1
    \\13647d41 bcdutrunc. 27, 4, 15
    \\11a62d01 bcdtrunc. 13, 6, 5, 0
    \\13a7d581 bcdcfn. 29, 26, 0
    \\10069781 bcdcfz. 0, 18, 1
    \\11242d81 bcdctz. 9, 5, 0
    \\1082ff81 bcdcfsq. 4, 31, 1
    \\137fbf81 bcdsetsgn. 27, 23, 1
    \\12c59d81 bcdctn. 22, 19
    \\1100fd81 bcdctsq. 8, 31
    \\7c3d62ac dst 29, 12, 1
    \\7e1a12ac dstt 26, 2, 0
    \\7c0a4aec dstst 10, 9, 0
    \\7e3d72ec dststt 29, 14, 1
    \\7c20066c dss 1
    \\7e00066c dssall
    \\f040b003 xsaddsp 34, 0, 54
    \\f2d3b00a xsmaddasp 22, 19, 54
    \\f3d4c81c xscmpeqdp 30, 52, 25
    \\f0c16840 xssubsp 6, 1, 13
    \\f30ac84e xsmaddmsp 24, 42, 57
    \\f084f858 xscmpgtdp 4, 4, 31
    \\f26d3082 xsmulsp 19, 13, 38
    \\f133388e xsmsubasp 9, 51, 39
    \\f0297092 xxmrghw 1, 9, 46
    \\f170c09c xscmpgedp 11, 48, 24
    \\f3f0c0c4 xsdivsp 31, 48, 24
    \\f12ff0cb xsmsubmsp 41, 15, 62
    \\f32cb8d7 xxperm 57, 44, 55
    \\f16d9907 xsadddp 43, 45, 51
    \\f38a110e xsmaddadp 28, 42, 34
    \\f255b144 xssubdp 18, 53, 22
    \\f343614d xsmaddmdp 58, 35, 12
    \\f092a984 xsmuldp 4, 50, 21
    \\f16d118d xsmsubadp 43, 45, 2
    \\f06b9991 xxmrglw 35, 11, 19
    \\f340b9c3 xsdivdp 58, 0, 55
    \\f365b9ca xsmsubmdp 27, 5, 55
    \\f3fad9d6 xxpermr 31, 58, 59
    \\f3b0fa00 xvaddsp 29, 16, 31
    \\f32dda0f xvmaddasp 57, 45, 59
    \\f389aa40 xvsubsp 28, 9, 21
    \\f1769a4f xvmaddmsp 43, 54, 51
    \\f3f39a87 xvmulsp 63, 51, 51
    \\f2595a8d xvmsubasp 50, 57, 11
    \\f098bac5 xvdivsp 36, 56, 23
    \\f088faca xvmsubmsp 4, 8, 63
    \\f2b8bb02 xvadddp 21, 24, 55
    \\f1c3530b xvmaddadp 46, 3, 42
    \\f30f9342 xvsubdp 24, 15, 50
    \\f3c66b4c xvmaddmdp 30, 38, 13
    \\f165eb81 xvmuldp 43, 5, 29
    \\f1b9db8e xvmsubadp 13, 57, 59
    \\f277d3c5 xvdivdp 51, 55, 26
    \\f1830bcd xvmsubmdp 44, 35, 1
    \\f3287401 xsmaxcdp 57, 8, 14
    \\f05bbc0d xsnmaddasp 34, 59, 23
    \\f1e0d445 xsmincdp 47, 32, 26
    \\f3956c4c xsnmaddmsp 28, 53, 13
    \\f320bc86 xsmaxjdp 25, 32, 55
    \\f0a8348c xsnmsubasp 5, 40, 6
    \\f3cb54c7 xsminjdp 62, 43, 42
    \\f10bb4ca xsnmsubmsp 8, 11, 54
    \\f244a502 xsmaxdp 18, 4, 52
    \\f0ce4d0b xsnmaddadp 38, 14, 41
    \\f2a3c541 xsmindp 53, 3, 24
    \\f3d3ad4e xsnmaddmdp 30, 51, 53
    \\f1138d56 xxlorc 8, 51, 49
    \\f028fd81 xscpsgndp 33, 8, 31
    \\f25e7d8b xsnmsubadp 50, 30, 47
    \\f0d66d95 xxlnand 38, 54, 13
    \\f1782dca xsnmsubmdp 11, 24, 37
    \\f2f195d7 xxleqv 55, 49, 50
    \\f0d4f600 xvmaxsp 6, 20, 30
    \\f1a68e0e xvnmaddasp 13, 38, 49
    \\f378e647 xvminsp 59, 56, 60
    \\f085864a xvnmaddmsp 4, 5, 48
    \\f2932682 xvcpsgnsp 20, 19, 36
    \\f164be8a xvnmsubasp 11, 4, 55
    \\f074e6ce xvnmsubmsp 3, 52, 60
    \\f3ae3700 xvmaxdp 29, 14, 6
    \\f047f70d xvnmaddadp 34, 39, 30
    \\f0900f40 xvmindp 4, 16, 1
    \\f0e5874b xvnmaddmdp 39, 5, 48
    \\f2dcbf81 xvcpsgndp 54, 28, 23
    \\f2413f8d xvnmsubadp 50, 33, 7
    \\f0867fc9 xvnmsubmdp 36, 6, 15
    \\f266fec4 xviexpsp 19, 38, 31
    \\f0d91fc6 xviexpdp 6, 57, 35
    \\f3d67a18 xvcmpeqsp 30, 22, 15
    \\f1f8fe1f xvcmpeqsp. 47, 56, 63
    \\f2457a59 xvcmpgtsp 50, 5, 15
    \\f21d6e5e xvcmpgtsp. 16, 61, 45
    \\f1395a99 xvcmpgesp 41, 25, 11
    \\f1ddde9f xvcmpgesp. 46, 61, 59
    \\f19e6318 xvcmpeqdp 12, 30, 12
    \\f1358f1e xvcmpeqdp. 9, 53, 49
    \\f016c35b xvcmpgtdp 32, 22, 56
    \\f1ff8758 xvcmpgtdp. 15, 31, 16
    \\f3875b99 xvcmpgedp 60, 7, 11
    \\f1591f9f xvcmpgedp. 42, 57, 35
    \\f393b91c xscmpudp 7, 51, 23
    \\f31f195a xscmpodp 6, 31, 35
    \\f11fe1da xscmpexpdp 2, 31, 60
    \\f201d9e8 xstdivdp 4, 1, 27
    \\f08ff2ec xvtdivsp 1, 47, 30
    \\f29e13ec xvtdivdp 5, 62, 2
    \\f2d2da12 xxsldwi 22, 18, 59, 2
    \\f234e1fb xxsel 49, 20, 60, 39
    \\f049e053 xxmrghd 34, 9, 60
    \\f2b98357 xxmrgld 53, 57, 48
    \\f22c6057 xxspltd 49, 44, 0
    \\f0f29786 xvmovdp 7, 50
    \\f2ee7687 xvmovsp 55, 46
    \\f3805121 xscvdpuxws 60, 10
    \\f020d126 xsrdpi 1, 58
    \\f040a829 xsrsqrtesp 34, 21
    \\f260102e xssqrtsp 19, 34
    \\f0207960 xscvdpsxws 1, 15
    \\f0c08966 xsrdpiz 6, 49
    \\f160f868 xsresp 11, 31
    \\f2c0c9a4 xsrdpip 22, 25
    \\f140512b xsrsqrtedp 42, 42
    \\f320612c xssqrtdp 25, 12
    \\f3c071e4 xsrdpim 30, 14
    \\f2005969 xsredp 48, 11
    \\f120a1ad xsrdpic 41, 20
    \\f260b221 xvcvspuxws 51, 22
    \\f1a0e224 xvrspi 13, 28
    \\f3c06a2a xvrsqrtesp 30, 45
    \\f0404a2f xvsqrtsp 34, 41
    \\f0c01a62 xvcvspsxws 6, 35
    \\f3e02a67 xvrspiz 63, 37
    \\f2206a6a xvresp 17, 45
    \\f28012a1 xvcvuxwsp 52, 2
    \\f260c2a6 xvrspip 19, 56
    \\f180a2ad xvrspic 44, 20
    \\f32092e0 xvcvsxwsp 25, 18
    \\f04022e5 xvrspim 34, 4
    \\f1009b21 xvcvdpuxws 40, 19
    \\f260e324 xvrdpi 19, 28
    \\f0805b2a xvrsqrtedp 4, 43
    \\f140232c xvsqrtdp 10, 4
    \\f120eb60 xvcvdpsxws 9, 29
    \\f3606b64 xvrdpiz 27, 13
    \\f020036a xvredp 1, 32
    \\f3a093a2 xvcvuxwdp 29, 50
    \\f1e073a5 xvrdpip 47, 14
    \\f1a03bae xvrdpic 13, 39
    \\f02073e2 xvcvsxwdp 1, 46
    \\f38073e7 xvrdpim 60, 46
    \\f1c05c24 xscvdpsp 14, 11
    \\f100642f xscvdpspn 40, 44
    \\f1e0ec67 xsrsp 47, 61
    \\f3a05ca0 xscvuxdsp 29, 11
    \\f3c074e1 xscvsxdsp 62, 14
    \\f0401d21 xscvdpuxds 34, 3
    \\f0408527 xscvspdp 34, 48
    \\f380552d xscvspdpn 60, 10
    \\f3807562 xscvdpsxds 28, 46
    \\f160bd67 xsabsdp 43, 55
    \\f220dda0 xscvuxddp 17, 27
    \\f3e055a7 xsnabsdp 63, 42
    \\f1403de2 xscvsxddp 10, 39
    \\f020fde6 xsnegdp 1, 63
    \\f1c0b621 xvcvspuxds 46, 22
    \\f1c04627 xvcvdpsp 46, 40
    \\f0604661 xvcvspsxds 35, 8
    \\f2605e67 xvabssp 51, 43
    \\f000e6a2 xvcvuxdsp 0, 60
    \\f08066a4 xvnabssp 4, 12
    \\f300eee0 xvcvsxdsp 24, 29
    \\f120a6e4 xvnegsp 9, 20
    \\f0e04721 xvcvdpuxds 39, 8
    \\f2e02726 xvcvspdp 23, 36
    \\f0e0d763 xvcvdpsxds 39, 58
    \\f300a764 xvabsdp 24, 20
    \\f2e06fa3 xvcvuxddp 55, 45
    \\f300efa6 xvnabsdp 24, 61
    \\f360a7e1 xvcvsxddp 59, 20
    \\f3c0ffe4 xvnegdp 30, 31
    \\f000c1a8 xstsqrtdp 0, 24
    \\f100f2aa xvtsqrtsp 2, 62
    \\f3808baa xvtsqrtdp 7, 49
    \\f0415a93 xxspltw 34, 43, 1
    \\f3a01a96 xxextractuw 29, 35, 0
    \\f1af52d4 xxinsertw 13, 10, 15
    \\f0022ad1 xxspltib 32, 69
    \\f19f1ad0 lxvkq 12, 3
    \\f040776e xvxexpdp 2, 46
    \\f2c10f6f xvxsigdp 54, 33
    \\f227cf6c xxbrh 17, 25
    \\f3a8c76f xvxexpsp 61, 56
    \\f1691f6f xvxsigsp 43, 35
    \\f1cfff6d xxbrw 46, 31
    \\f257276d xxbrd 50, 4
    \\f238976f xvcvhpsp 49, 50
    \\f1795f6f xvcvsphp 43, 43
    \\f1dfdf6d xxbrq 46, 27
    \\f1b0f76f xvcvbf16spn 45, 62
    \\f0b1c76d xvcvspbf16 37, 24
    \\f2021f6c xvtlsbb 4, 3
    \\f350d56e xscvhpdp 26, 58
    \\f2b1e56c xscvdphp 21, 28
    \\f3a0ad6e xsxexpdp 29, 53
    \\f0413d6e xsxsigdp 2, 39
    \\f2a40f2d xsiexpdp 53, 4, 1
    \\f1dab5a8 xststdcdp 3, 22, 90
    \\f0cd7caa xststdcsp 1, 47, 77
    \\f1a0eeab xvtstdcsp 45, 61, 0
    \\f3653fed xvtstdcdp 59, 7, 101
    \\f303ef29 xxgenpcvbm 56, 29, 3
    \\f363c72a xxgenpcvhm 27, 24, 3
    \\f2a2a769 xxgenpcvwm 53, 20, 2
    \\f141a76a xxgenpcvdm 10, 20, 1
    \\ff3ef008 xsaddqp 25, 30, 30
    \\fc204048 xsmulqp 1, 0, 8
    \\fdd37408 xssubqp 14, 19, 14
    \\fe6ad448 xsdivqp 19, 10, 26
    \\ff5d8b08 xsmaddqp 26, 29, 17
    \\fd495348 xsmsubqp 10, 9, 10
    \\fe686388 xsnmaddqp 19, 8, 12
    \\ff6013c8 xsnmsubqp 27, 0, 2
    \\fe4ef8c8 xscpsgnqp 18, 14, 31
    \\ffaad088 xscmpeqqp 29, 10, 26
    \\fd5c3188 xscmpgeqp 10, 28, 6
    \\ff0aa1c8 xscmpgtqp 24, 10, 20
    \\ff8da548 xsmaxcqp 28, 13, 20
    \\ffbe0dc8 xsmincqp 29, 30, 1
    \\fed53ec8 xsiexpqp 22, 21, 7
    \\fe6b7809 xsaddqpo 19, 11, 15
    \\fe24c049 xsmulqpo 17, 4, 24
    \\fd0e7409 xssubqpo 8, 14, 14
    \\fc579449 xsdivqpo 2, 23, 18
    \\fe862b09 xsmaddqpo 20, 6, 5
    \\ff58c349 xsmsubqpo 26, 24, 24
    \\ff12eb89 xsnmaddqpo 24, 18, 29
    \\fdc2a3c9 xsnmsubqpo 14, 2, 20
    \\fd084908 xscmpoqp 2, 8, 9
    \\fe994508 xscmpuqp 5, 25, 8
    \\fd9fb148 xscmpexpqp 3, 31, 22
    \\ffd8fd88 xststdcqp 7, 31, 88
    \\fd60a648 xsabsqp 11, 20
    \\fec2b648 xsxexpqp 22, 22
    \\fee80e48 xsnabsqp 23, 1
    \\fd90fe48 xsnegqp 12, 31
    \\ff920648 xsxsigqp 28, 0
    \\ff5bee48 xssqrtqp 26, 29
    \\fe9b2649 xssqrtqpo 20, 4
    \\fc616688 xscvqpuwz 3, 12
    \\fc428688 xscvudqp 2, 16
    \\fc695688 xscvqpswz 3, 10
    \\ff8a2688 xscvsdqp 28, 4
    \\ff71a688 xscvqpudz 27, 20
    \\fc74d688 xscvqpdp 3, 26
    \\ffd60688 xscvdpqp 30, 0
    \\fd794688 xscvqpsdz 11, 8
    \\fea00e88 xscvqpuqz 21, 1
    \\ff038688 xscvuqqp 24, 16
    \\ffe8e688 xscvqpsqz 31, 28
    \\ff4b1e88 xscvsqqp 26, 3
    \\fd541e89 xscvqpdpo 10, 3
    \\ffc0aa0a xsrqpi 0, 30, 21, 1
    \\fe40600b xsrqpix 0, 18, 12, 0
    \\fec08e4a xsrqpxp 0, 22, 17, 3
    \\7f9f6018 lxsiwzx 28, 31, 12
    \\7e15b098 lxsiwax 16, 21, 22
    \\7c685919 stxsiwx 35, 8, 11
    \\7d161a99 lxvdsx 40, 22, 3
    \\7f7ccc19 lxsspx 59, 28, 25
    \\7ca23d18 stxsspx 5, 2, 7
    \\7d13ead9 lxvwsx 40, 19, 29
    \\7e4386d9 lxvb16x 50, 3, 16
    \\7e57ae58 lxvh8x 18, 23, 21
    \\7cdacfd9 stxvb16x 38, 26, 25
    \\7fbd8759 stxvh8x 61, 29, 16
    \\7deff21b lxvl 47, 15, 30
    \\7da3ea5b lxvll 45, 3, 29
    \\7fa3431a stxvl 29, 3, 8
    \\7d425b5a stxvll 10, 2, 11
    \\7eb0b61b lxsibzx 53, 16, 22
    \\7fd3ce5b lxsihzx 62, 19, 25
    \\7d1f6f1b stxsibx 40, 31, 13
    \\7f38e75b stxsihx 57, 24, 28
    \\7ec5381b lxvrbx 54, 5, 7
    \\7fc7185a lxvrhx 30, 7, 3
    \\7d75989b lxvrwx 43, 21, 19
    \\7da290da lxvrdx 13, 2, 18
    \\7cf3e11a stxvrbx 7, 19, 28
    \\7d97395b stxvrhx 44, 23, 7
    \\7fe5899a stxvrwx 31, 5, 17
    \\7ccb01db stxvrdx 38, 11, 0
    \\7ce37b66 mtvsrdd 7, 3, 15
    \\7da13a9a lxvpx 44, 1, 7
    \\7cafbb9a stxvpx 36, 15, 23
    \\7d8b0267 mfvsrld 11, 44
    \\7ecd0326 mtvsrws 22, 13
    \\7f100067 mfvrd 16, 24
    \\7c0400e7 mfvrwz 4, 0
    \\7d380167 mtvrd 9, 24
    \\7caa01a7 mtvrwa 5, 10
    \\7c9c01e7 mtvrwz 4, 28
    \\f7f875f9 lxv 63, 30192(24)
    \\f4b33b55 stxv 5, 15184(19)
    \\e6e31f4a lxsd 23, 8008(3)
    \\e6edfd53 lxssp 23, -688(13)
    \\f7d21b5e stxsd 30, 7004(18)
    \\f7a7e45f stxssp 29, -7076(7)
    \\1820ae40 lxvp 32, -20928(0)
    \\1bb5e571 stxvp 60, -6800(21)
    \\ee99101a xvi8ger4 5, 25, 34
    \\ec0a3010 xvi8ger4pp 0, 10, 6
    \\ef829b1a xvi8ger4spp 7, 2, 51
    \\0790f047ef8ce81a pmxvi8ger4 7, 12, 61, 4, 7, 15
    \\07904076ee148014 pmxvi8ger4pp 4, 52, 16, 7, 6, 4
    \\0790808eec9e4b1c pmxvi8ger4spp 1, 62, 9, 8, 14, 8
    \\ef01725c xvi16ger2 6, 33, 14
    \\ee12bb5c xvi16ger2pp 4, 50, 23
    \\ec08c95a xvi16ger2s 0, 8, 57
    \\ec972156 xvi16ger2spp 1, 55, 36
    \\ef1a799c xvbf16ger2 6, 58, 15
    \\ef94d996 xvbf16ger2pp 7, 52, 59
    \\ec079392 xvbf16ger2np 0, 7, 50
    \\ee8cbd90 xvbf16ger2pn 5, 12, 23
    \\ec1d2794 xvbf16ger2nn 0, 61, 4
    \\ef14b09c xvf16ger2 6, 52, 22
    \\ee16e890 xvf16ger2pp 4, 22, 29
    \\ee1fca92 xvf16ger2np 4, 31, 57
    \\ed8c2c90 xvf16ger2pn 3, 12, 5
    \\ee010694 xvf16ger2nn 4, 33, 0
    \\07908040ec17aa5c pmxvi16ger2 0, 55, 21, 4, 0, 2
    \\0790c009ed06a35c pmxvi16ger2pp 2, 38, 20, 0, 9, 3
    \\079080e9ed97e15a pmxvi16ger2s 3, 23, 60, 14, 9, 2
    \\079080deed055956 pmxvi16ger2spp 2, 37, 43, 13, 14, 2
    \\07908043ef0a619a pmxvbf16ger2 6, 10, 44, 4, 3, 2
    \\0790401bee965994 pmxvbf16ger2pp 5, 54, 11, 1, 11, 1
    \\079000b6ef12bb96 pmxvbf16ger2np 6, 50, 55, 11, 6, 0
    \\07904026ef1d7590 pmxvbf16ger2pn 6, 29, 14, 2, 6, 1
    \\079040dcec8e5790 pmxvbf16ger2nn 1, 14, 10, 13, 12, 1
    \\07900083ee08189a pmxvf16ger2 4, 8, 35, 8, 3, 0
    \\0790409eec13f092 pmxvf16ger2pp 0, 19, 62, 9, 14, 1
    \\0790c028ec003296 pmxvf16ger2np 0, 32, 38, 2, 8, 3
    \\079040caef81b496 pmxvf16ger2pn 7, 33, 54, 12, 10, 1
    \\079080ebef8cae90 pmxvf16ger2nn 7, 12, 21, 14, 11, 2
    \\ed01f91c xvi4ger8 2, 33, 31
    \\ee856912 xvi4ger8pp 5, 5, 45
    \\07903555ed83891e pmxvi4ger8 3, 35, 49, 5, 5, 53
    \\07903596ec880110 pmxvi4ger8pp 1, 8, 0, 9, 6, 53
    \\ef14c0de xvf32ger 6, 52, 56
    \\ec0548d2 xvf32gerpp 0, 5, 41
    \\ec08aad2 xvf32gernp 0, 8, 53
    \\ed9accd6 xvf32gerpn 3, 58, 57
    \\ee14eed6 xvf32gernn 4, 52, 61
    \\079000e1ef0710d8 pmxvf32ger 6, 7, 2, 14, 1
    \\079000faec9640d4 pmxvf32gerpp 1, 54, 8, 15, 10
    \\0790007cef1cc2d2 pmxvf32gernp 6, 28, 56, 7, 12
    \\07900045ee90dcd0 pmxvf32gerpn 5, 16, 27, 4, 5
    \\07900033ec9766d0 pmxvf32gernn 1, 23, 12, 3, 3
    \\ef9ef9dc xvf64ger 7, 62, 31
    \\ee0641d4 xvf64gerpp 4, 38, 8
    \\ef9a3bd4 xvf64gernp 7, 58, 7
    \\ef14a5d6 xvf64gerpn 6, 52, 52
    \\ef9477d2 xvf64gernn 7, 20, 46
    \\07900098ec98e9dc pmxvf64ger 1, 56, 29, 9, 2
    \\079000c8ec9c89d4 pmxvf64gerpp 1, 60, 17, 12, 2
    \\079000c0ed0cb3d2 pmxvf64gernp 2, 12, 54, 12, 0
    \\0790001ced04a5d6 pmxvf64gerpn 2, 36, 52, 1, 3
    \\07900080ec0827d2 pmxvf64gernn 0, 8, 36, 8, 0
    \\7f800162 xxmfacc 7
    \\7e810162 xxmtacc 5
    \\7d030162 xxsetaccz 2
    \\060051548b7aaa67 plbz 27, 1364503143(26), 0
    \\0603232fa02049d3 plhz 1, -3704665645(0), 0
    \\0613585da88034ec plha 4, -2812463892(0), 1
    \\060121148254670e plwz 18, 4849952526(20), 0
    \\04037072a50a7526 plwa 8, -2408418010(10), 0
    \\04027153e78598a7 pld 28, -6688630617(5), 0
    \\060085e99973cee8 pstb 11, 2246692584(19), 0
    \\06022fb3b30d3a7f psth 24, -7789659521(13), 0
    \\0600af579026e3ca pstw 1, 2941772746(6), 0
    \\0401d868f7001ae5 pstd 24, 7925668581(0), 0
    \\0601be25c147b1b2 plfs 10, 7485108658(7), 0
    \\06020a08cbd4a065 plfd 30, -8421597083(20), 0
    \\0601f694d2d8a944 pstfs 22, 8431905092(24), 0
    \\06034070da4cf753 pstfd 18, -3213822125(12), 0
    \\04039bb5aac8bf0a plxsd 22, -1682587894(8), 0
    \\040348f3ac3322d0 plxssp 1, -3071073584(19), 0
    \\0400ca57bb980db6 pstxsd 28, 3394702774(24), 0
    \\04017045bd20d9e4 pstxssp 9, 6178593252(0), 0
    \\0410157ecba03b91 plxv 29, 360594321(0), 1
    \\040194acdf91d160 pstxv 60, 6789321056(17), 0
    \\04108e64eba0ae8d plxvp 60, 2388962957(0), 1
    \\0402ed92f936d233 pstxvp 40, -4604112333(22), 0
    \\0603b31d39eb23d5 paddi 15, 11, -1289935915, 0
    \\0603c80939401ee0 pli 10, -938926368
    \\0600e56239783f97 pla 11, 3848421271(24)
    \\060355d73b676d4b psubi 27, 7, 2854785717
    \\0500e01483879830 xxspltiw 60, 3759446064
    \\050012f28185f2e1 xxspltidp 44, 317911777
    \\0500437883c3293c xxsplti32dx 62, 1, 1131948348
    \\05000000844fdc0a xxblendvb 2, 15, 59, 48
    \\0500000084572791 xxblendvh 34, 23, 4, 30
    \\0500000087002564 xxblendvw 24, 32, 4, 21
    \\05000000858e3eb0 xxblendvd 12, 14, 7, 26
    \\0500000388654005 xxpermx 35, 37, 8, 0, 3
    \\0500004b89a0361c xxeval 13, 32, 6, 56, 75
    \\eebda004 dadd 21, 29, 20
    \\ed4b7805 dadd. 10, 11, 15
    \\ee063c04 dsub 16, 6, 7
    \\ed656405 dsub. 11, 5, 12
    \\ec947044 dmul 4, 20, 14
    \\effe5845 dmul. 31, 30, 11
    \\ec97bc44 ddiv 4, 23, 23
    \\edc59c45 ddiv. 14, 5, 19
    \\ee2b46c4 diex 17, 11, 8
    \\edaa1ec5 diex. 13, 10, 3
    \\ee21dc06 dqua 17, 1, 27, 2
    \\ed7a1e07 dqua. 11, 26, 3, 3
    \\eeab8646 drrnd 21, 11, 16, 3
    \\ec1d4847 drrnd. 0, 29, 9, 0
    \\ec8198c6 drintx 1, 4, 19, 0
    \\ece048c7 drintx. 0, 7, 9, 0
    \\ef404dc6 drintn 0, 26, 9, 2
    \\ed0183c7 drintn. 1, 8, 16, 1
    \\ef806a44 dctfix 28, 13
    \\ef003245 dctfix. 24, 6
    \\ec2022c4 dxex 1, 4
    \\ec209ac5 dxex. 1, 19
    \\eec0e284 ddedpd 0, 22, 28
    \\ec28f285 ddedpd. 1, 1, 30
    \\ed003684 denbcd 0, 8, 6
    \\ee705e85 denbcd. 1, 19, 11
    \\ee7edc84 dscli 19, 30, 55
    \\ef1a8085 dscli. 24, 26, 32
    \\ee17b8c4 dscri 16, 23, 46
    \\ec510cc5 dscri. 2, 17, 3
    \\ed40a644 dcffix 10, 20
    \\ee600e45 dcffix. 19, 1
    \\ee11a504 dcmpu 4, 17, 20
    \\ed0bf904 dcmpo 2, 11, 31
    \\ed0b9144 dtstex 2, 11, 18
    \\ec94bd44 dtstsf 1, 20, 23
    \\efa4a546 dtstsfi 7, 36, 20
    \\ec003184 dtstdc 0, 0, 12
    \\ed0289c4 dtstdg 2, 2, 34
    \\fe1cb004 daddq 16, 28, 22
    \\fe526005 daddq. 18, 18, 12
    \\ff120404 dsubq 24, 18, 0
    \\fe54d405 dsubq. 18, 20, 26
    \\fd843044 dmulq 12, 4, 6
    \\fc425045 dmulq. 2, 2, 10
    \\fed40444 ddivq 22, 20, 0
    \\fe561445 ddivq. 18, 22, 2
    \\ff42a6c4 diexq 26, 2, 20
    \\fe54d6c5 diexq. 18, 20, 26
    \\fe164006 dquaq 16, 22, 8, 0
    \\fc020607 dquaq. 0, 2, 0, 3
    \\fd9b3246 drrndq 12, 27, 6, 1
    \\fc477247 drrndq. 2, 7, 14, 1
    \\fd019487 dquaiq. 1, 8, 18, 2
    \\ff8052c6 drintxq 0, 28, 10, 1
    \\fd0184c7 drintxq. 1, 8, 16, 2
    \\fe0067c6 drintnq 0, 16, 12, 3
    \\fd01e3c7 drintnq. 1, 8, 28, 1
    \\fd60b244 dctfixq 11, 22
    \\ff802245 dctfixq. 28, 4
    \\fe6042c4 dxexq 19, 8
    \\fe80e2c5 dxexq. 20, 28
    \\fdc02284 ddedpdq 0, 14, 4
    \\fec8c285 ddedpdq. 1, 22, 24
    \\fc40c684 denbcdq 0, 2, 24
    \\ff004685 denbcdq. 0, 24, 8
    \\fc160484 dscliq 0, 22, 1
    \\ffc8e885 dscliq. 30, 8, 58
    \\fd84a0c4 dscriq 12, 4, 40
    \\fc8870c5 dscriq. 4, 8, 28
    \\fd00a644 dcffixq 8, 20
    \\fd40be45 dcffixq. 10, 23
    \\fc127504 dcmpuq 0, 18, 14
    \\ff883104 dcmpoq 7, 8, 6
    \\fc060144 dtstexq 0, 6, 0
    \\ff147544 dtstsfq 6, 20, 14
    \\fe02f546 dtstsfiq 4, 2, 30
    \\fd029d84 dtstdcq 2, 2, 39
    \\fc1829c4 dtstdgq 0, 24, 10
    \\efc0d204 dctdp 30, 26
    \\ef008205 dctdp. 24, 16
    \\fc002204 dctqpq 0, 4
    \\fcc00205 dctqpq. 6, 0
    \\ed600604 drsp 11, 0
    \\ed006e05 drsp. 8, 13
    \\fdc04604 drdpq 14, 8
    \\fe801605 drdpq. 20, 2
    \\fcc0ffc4 dcffixqq 6, 31
    \\fe0117c4 dctfixqq 16, 2
    \\7f2b8c14 addco 25, 11, 17
    \\7fa51c15 addco. 29, 5, 3
    \\7ed8d514 addeo 22, 24, 26
    \\7e6cbd15 addeo. 19, 12, 23
    \\7fa1ec10 subfco 29, 1, 29
    \\7f9fdc11 subfco. 28, 31, 27
    \\7f9acd10 subfeo 28, 26, 25
    \\7eab1511 subfeo. 21, 11, 2
    \\7def05d4 addmeo 15, 15
    \\7d1805d5 addmeo. 8, 24
    \\7c9505d0 subfmeo 4, 21
    \\7ea505d1 subfmeo. 21, 5
    \\7f290594 addzeo 25, 9
    \\7ffb0595 addzeo. 31, 27
    \\7fe70590 subfzeo 31, 7
    \\7d570591 subfzeo. 10, 23
    \\7edc04d0 nego 22, 28
    \\7c3704d1 nego. 1, 23
    \\7e8885d6 mullwo 20, 8, 16
    \\7ebdadd7 mullwo. 21, 29, 21
    \\7d050dd2 mulldo 8, 5, 1
    \\7cf745d3 mulldo. 7, 23, 8
    \\7c6f77d6 divwo 3, 15, 14
    \\7d793fd7 divwo. 11, 25, 7
    \\7e736796 divwuo 19, 19, 12
    \\7ddcd797 divwuo. 14, 28, 26
    \\7d6037d2 divdo 11, 0, 6
    \\7ee67fd3 divdo. 23, 6, 15
    \\7efc1792 divduo 23, 28, 2
    \\7ced6793 divduo. 7, 13, 12
    \\7f17d756 divweo 24, 23, 26
    \\7ef75f57 divweo. 23, 23, 11
    \\7db4ff16 divweuo 13, 20, 31
    \\7f188f17 divweuo. 24, 24, 17
    \\7d99af52 divdeo 12, 25, 21
    \\7fb39f53 divdeo. 29, 19, 19
    \\7c3ee712 divdeuo 1, 30, 28
    \\7d3a3f13 divdeuo. 9, 26, 7
    \\7d6a19b8 cfuged 10, 11, 3
    \\7e2e7138 pdepd 14, 17, 14
    \\7e0de178 pextd 13, 16, 28
    \\7ec95076 cntlzdm 9, 22, 10
    \\7e4b1c76 cnttzdm 11, 18, 3
    \\7cf801b6 brh 24, 7
    \\7d420136 brw 2, 10
    \\7d340176 brd 20, 9
    \\7c580274 cbcdtd 24, 2
    \\7ea00234 cdtbcd 0, 21
    \\7e497894 addg6s 18, 9, 15
    \\7df80300 setbc 15, 24
    \\7c920340 setbcr 4, 18
    \\7c5d0380 setnbc 2, 29
    \\7e6803c0 setnbcr 19, 8
    \\7db02180 cmprb 3, 1, 16, 4
    \\7e1881c0 cmpeqb 4, 24, 16
    \\7d80a6f4 extswsli 0, 12, 20
    \\7cc54ef5 extswsli. 5, 6, 9
    \\7de205e6 darn 15, 2
    \\7c33d60c copy 19, 26
    \\7c39070d paste. 25, 0
    \\7c00068c cpabort
    \\7d800480 mcrxrx 3
    \\4fb3a844 addpcis 29, -22426
    \\13b3a215 mtvsrbmi 29, 41511
    \\68000000 xnop
    \\e0955120 lq 4, 20768(21)
    \\7c14922c dcbt 20, 18
    \\7c1b11ec dcbtst 27, 2
    \\7c716a2c dcbtct 17, 13, 3
    \\7c5b3a2c dcbtds 27, 7, 2
    \\7da2f9ec dcbtstct 2, 31, 13
    \\7d4099ec dcbtstds 0, 19, 10
    \\7e0e722c dcbtt 14, 14
    \\7e1c31ec dcbtstt 28, 6
    \\7cba68ac dcbf 26, 13, 5
    \\7c1b67be icbiep 27, 12
    \\7c1678fe dcbfep 22, 15
    \\7c11f87e dcbstep 17, 31
    \\7c0a1ffe dcbzep 10, 3
    \\7e388cbe lfdepx 17, 24, 17
    \\7caaddbe stfdepx 5, 10, 27
    \\7c44525c mfbhrbe 2, 138
    \\7c00035c clrbhrb
    \\7c3e58ac dcbfl 30, 11
    \\7c7e40ac dcbflp 30, 8
    \\7c8008ac dcbfps 0, 1
    \\7cc710ac dcbstps 7, 2
    \\7c0004ac sync 0
    \\7c8004ac phwsync
    \\7ca004ac plwsync
    \\7c2104ac stncisync
    \\7c0204ac stcisync
    \\7c0304ac stsync
    \\7c00003c wait 0, 0
    \\7c20003c waitrsv
    \\7c40003c pause_short
    \\7c002fa4 tlbld 5
    \\7c0087e4 tlbli 16
    \\7e00c29c mfpmr 16, 768
    \\7f095b9c mtpmr 361, 24
    \\4c200004 lnia 1
    \\fc61048e mffsce 3
    \\ffd6348e mffscrn 30, 6
    \\fc57148e mffscrni 2, 2
    \\ff140c8e mffscdrn 24, 1
    \\fdd5148e mffscdrni 14, 2
    \\fe38048e mffsl 17
    \\7ed4e6aa lbzcix 22, 20, 28
    \\7ce9ee6a lhzcix 7, 9, 29
    \\7fb4662a lwzcix 29, 20, 12
    \\7e1f76ea ldcix 16, 31, 14
    \\7fef97aa stbcix 31, 15, 18
    \\7fbaa76a sthcix 29, 26, 20
    \\7d8bf72a stwcix 12, 11, 30
    \\7e3687ea stdcix 17, 22, 16
    \\7e3648be lbepx 17, 22, 9
    \\7d6bfa3e lhepx 11, 11, 31
    \\7e3ae03e lwepx 17, 26, 28
    \\7cbb29be stbepx 5, 27, 5
    \\7e66633e sthepx 19, 6, 12
    \\7c82d13e stwepx 4, 2, 26
    \\7ee925a4 hashst 4, -328(9)
    \\7f15fde5 hashchk 31, -64(21)
    \\7c04ad24 hashstp 21, -512(4)
    \\7db86565 hashchkp 12, -152(24)
    \\4c0002e4 stop
    \\4c000364 nap
    \\4c000066 rfci
    \\4c00004e rfdi
    \\4c00004c rfmci
    \\4c000224 hrfid
    \\4c000924 rfebb 1
    \\44000481 scv 36
    \\00000200 attn
    \\fd9a6100 ftdiv 3, 26, 12
    \\fe00d140 ftsqrt 4, 26
    \\7fe000a6 mfmsr 31
    \\7d6a01a4 mtsr 10, 11
    \\7eec04a6 mfsr 23, 12
    \\7dc009e4 mtsrin 14, 1
    \\7ec05526 mfsrin 22, 10
    \\7c0002e4 tlbia
    \\7c00046c tlbsync
    \\7c004364 slbie 8
    \\7f607324 slbmte 27, 14
    \\7d605f26 slbmfee 11, 11
    \\7ea0b6a6 slbmfev 21, 22
    \\7e80f7a7 slbfee. 20, 30
    \\7c0002a4 slbsync
    \\7d601ba4 slbieg 11, 3
    \\7c0006ec msgsync
    \\7c00d91c msgsndp 27
    \\7c008146 wrteei 1
    \\7d800106 wrtee 12
    \\7e4006ac mbar 18
    \\7c03d38c dccci 3, 26
    \\7c02278c iccci 2, 4
    \\7c51a02c icbt 2, 17, 20
    \\7c071dec dcba 7, 3
    \\7c3ce7ec dcbzl 28, 28
    \\7c00051d tbegin. 0
    \\7c00055d tend. 0
    \\7e00055d tendall.
    \\7c1b071d tabort. 27
    \\7f80059c tcheck 7
    \\7c0005dd tsr. 0
    \\7c0005dd tsuspend.
    \\7c2005dd tresume.
    \\7c1f075d treclaim. 31
    \\7c0007dd trechkpt.
    \\7e29c61d tabortwc. 17, 9, 24
    \\7e34965d tabortdc. 17, 20, 18
    \\7c401e99 lxvd2x 32+2, 0, 3
    \\f0642350 xxspltd %vs3, %v4, 1
    \\10221c06 vcmpequb. %v1, %v2, %v3
    \\7c0004ac sync
    \\7c2004ac sync 1
    \\7c001a2c dcbt 0, 3
    \\7c0020ac dcbf 0, 4
    \\7c7102a6 mfdscr 3
    \\7ca442a6 mfsprg4 5
    \\7ca443a6 mtsprg4 5
    \\18650020 lxvp 34, 32(5)
    \\ec8431d0 xvf64gerpp 1, 4, 6
    \\7c8082a6 mfspefscr 4
    \\7c801a64 tlbie 3, 4
;
