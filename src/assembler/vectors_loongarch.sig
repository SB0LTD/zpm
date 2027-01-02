//! Known encodings of LoongArch for vectors_test.sig: all that loongarch_table.sig has. Plain data; the
//! bytes were checked against another assembler.

pub const known =
    \\8f4b0070 vseq.b $vr15, $vr28, $vr18
    \\dc670074 xvseq.b $xr28, $xr30, $xr25
    \\efc50070 vseq.h $vr15, $vr15, $vr17
    \\7c9e0074 xvseq.h $xr28, $xr19, $xr7
    \\46470170 vseq.w $vr6, $vr26, $vr17
    \\b0520174 xvseq.w $xr16, $xr21, $xr20
    \\da900170 vseq.d $vr26, $vr6, $vr4
    \\4f950174 xvseq.d $xr15, $xr10, $xr5
    \\436a0270 vsle.b $vr3, $vr18, $vr26
    \\fd560274 xvsle.b $xr29, $xr23, $xr21
    \\82b60270 vsle.h $vr2, $vr20, $vr13
    \\ffd50274 xvsle.h $xr31, $xr15, $xr21
    \\98560370 vsle.w $vr24, $vr20, $vr21
    \\86060374 xvsle.w $xr6, $xr20, $xr1
    \\3b8e0370 vsle.d $vr27, $vr17, $vr3
    \\429c0374 xvsle.d $xr2, $xr2, $xr7
    \\1d510470 vsle.bu $vr29, $vr8, $vr20
    \\213f0474 xvsle.bu $xr1, $xr25, $xr15
    \\ebcd0470 vsle.hu $vr11, $vr15, $vr19
    \\fbc40474 xvsle.hu $xr27, $xr7, $xr17
    \\a82a0570 vsle.wu $vr8, $vr21, $vr10
    \\30580574 xvsle.wu $xr16, $xr1, $xr22
    \\e3d50570 vsle.du $vr3, $vr15, $vr21
    \\c9c90574 xvsle.du $xr9, $xr14, $xr18
    \\7e0f0670 vslt.b $vr30, $vr27, $vr3
    \\372d0674 xvslt.b $xr23, $xr9, $xr11
    \\19c50670 vslt.h $vr25, $vr8, $vr17
    \\2a8c0674 xvslt.h $xr10, $xr1, $xr3
    \\33130770 vslt.w $vr19, $vr25, $vr4
    \\8d700774 xvslt.w $xr13, $xr4, $xr28
    \\aa8d0770 vslt.d $vr10, $vr13, $vr3
    \\3ff00774 xvslt.d $xr31, $xr1, $xr28
    \\361c0870 vslt.bu $vr22, $vr1, $vr7
    \\c77b0874 xvslt.bu $xr7, $xr30, $xr30
    \\02b60870 vslt.hu $vr2, $vr16, $vr13
    \\b7b90874 xvslt.hu $xr23, $xr13, $xr14
    \\63560970 vslt.wu $vr3, $vr19, $vr21
    \\275b0974 xvslt.wu $xr7, $xr25, $xr22
    \\698d0970 vslt.du $vr9, $vr11, $vr3
    \\6a850974 xvslt.du $xr10, $xr11, $xr1
    \\df650a70 vadd.b $vr31, $vr14, $vr25
    \\9e140a74 xvadd.b $xr30, $xr4, $xr5
    \\e8920a70 vadd.h $vr8, $vr23, $vr4
    \\41bc0a74 xvadd.h $xr1, $xr2, $xr15
    \\1a1a0b70 vadd.w $vr26, $vr16, $vr6
    \\561e0b74 xvadd.w $xr22, $xr18, $xr7
    \\2f9e0b70 vadd.d $vr15, $vr17, $vr7
    \\38970b74 xvadd.d $xr24, $xr25, $xr5
    \\ae360c70 vsub.b $vr14, $vr21, $vr13
    \\a4390c74 xvsub.b $xr4, $xr13, $xr14
    \\27a40c70 vsub.h $vr7, $vr1, $vr9
    \\5ccf0c74 xvsub.h $xr28, $xr26, $xr19
    \\aa070d70 vsub.w $vr10, $vr29, $vr1
    \\c7340d74 xvsub.w $xr7, $xr6, $xr13
    \\9cd60d70 vsub.d $vr28, $vr20, $vr21
    \\93880d74 xvsub.d $xr19, $xr4, $xr2
    \\e53c4670 vsadd.b $vr5, $vr7, $vr15
    \\29644674 xvsadd.b $xr9, $xr1, $xr25
    \\74ed4670 vsadd.h $vr20, $vr11, $vr27
    \\aa8d4674 xvsadd.h $xr10, $xr13, $xr3
    \\631c4770 vsadd.w $vr3, $vr3, $vr7
    \\b3224774 xvsadd.w $xr19, $xr21, $xr8
    \\81b24770 vsadd.d $vr1, $vr20, $vr12
    \\8cbe4774 xvsadd.d $xr12, $xr20, $xr15
    \\e54f4870 vssub.b $vr5, $vr31, $vr19
    \\704f4874 xvssub.b $xr16, $xr27, $xr19
    \\85b74870 vssub.h $vr5, $vr28, $vr13
    \\a6964874 xvssub.h $xr6, $xr21, $xr5
    \\ca234970 vssub.w $vr10, $vr30, $vr8
    \\9b224974 xvssub.w $xr27, $xr20, $xr8
    \\f8984970 vssub.d $vr24, $vr7, $vr6
    \\b8fe4974 xvssub.d $xr24, $xr21, $xr31
    \\f2584a70 vsadd.bu $vr18, $vr7, $vr22
    \\bf754a74 xvsadd.bu $xr31, $xr13, $xr29
    \\908e4a70 vsadd.hu $vr16, $vr20, $vr3
    \\4e904a74 xvsadd.hu $xr14, $xr2, $xr4
    \\44444b70 vsadd.wu $vr4, $vr2, $vr17
    \\3f214b74 xvsadd.wu $xr31, $xr9, $xr8
    \\f8b64b70 vsadd.du $vr24, $vr23, $vr13
    \\c9ed4b74 xvsadd.du $xr9, $xr14, $xr27
    \\9d424c70 vssub.bu $vr29, $vr20, $vr16
    \\2a1a4c74 xvssub.bu $xr10, $xr17, $xr6
    \\1e8f4c70 vssub.hu $vr30, $vr24, $vr3
    \\05c14c74 xvssub.hu $xr5, $xr8, $xr16
    \\b2724d70 vssub.wu $vr18, $vr21, $vr28
    \\940e4d74 xvssub.wu $xr20, $xr20, $xr3
    \\e9f84d70 vssub.du $vr9, $vr7, $vr30
    \\fee04d74 xvssub.du $xr30, $xr7, $xr24
    \\61245c70 vadda.b $vr1, $vr3, $vr9
    \\ee215c74 xvadda.b $xr14, $xr15, $xr8
    \\42985c70 vadda.h $vr2, $vr2, $vr6
    \\8ac55c74 xvadda.h $xr10, $xr12, $xr17
    \\b30c5d70 vadda.w $vr19, $vr5, $vr3
    \\ac745d74 xvadda.w $xr12, $xr5, $xr29
    \\6fd95d70 vadda.d $vr15, $vr11, $vr22
    \\f8c65d74 xvadda.d $xr24, $xr23, $xr17
    \\f3176070 vabsd.b $vr19, $vr31, $vr5
    \\53786074 xvabsd.b $xr19, $xr2, $xr30
    \\01fa6070 vabsd.h $vr1, $vr16, $vr30
    \\ecaa6074 xvabsd.h $xr12, $xr23, $xr10
    \\5f046170 vabsd.w $vr31, $vr2, $vr1
    \\b40e6174 xvabsd.w $xr20, $xr21, $xr3
    \\70e06170 vabsd.d $vr16, $vr3, $vr24
    \\6a956174 xvabsd.d $xr10, $xr11, $xr5
    \\633c6270 vabsd.bu $vr3, $vr3, $vr15
    \\92616274 xvabsd.bu $xr18, $xr12, $xr24
    \\a2fb6270 vabsd.hu $vr2, $vr29, $vr30
    \\18df6274 xvabsd.hu $xr24, $xr24, $xr23
    \\457f6370 vabsd.wu $vr5, $vr26, $vr31
    \\7e316374 xvabsd.wu $xr30, $xr11, $xr12
    \\c3c26370 vabsd.du $vr3, $vr22, $vr16
    \\7df06374 xvabsd.du $xr29, $xr3, $xr28
    \\dc7d6470 vavg.b $vr28, $vr14, $vr31
    \\3a706474 xvavg.b $xr26, $xr1, $xr28
    \\70866470 vavg.h $vr16, $vr19, $vr1
    \\d4b66474 xvavg.h $xr20, $xr22, $xr13
    \\6d066570 vavg.w $vr13, $vr19, $vr1
    \\740c6574 xvavg.w $xr20, $xr3, $xr3
    \\a3926570 vavg.d $vr3, $vr21, $vr4
    \\a9bb6574 xvavg.d $xr9, $xr29, $xr14
    \\78356670 vavg.bu $vr24, $vr11, $vr13
    \\1e5f6674 xvavg.bu $xr30, $xr24, $xr23
    \\f3bd6670 vavg.hu $vr19, $vr15, $vr15
    \\6fcb6674 xvavg.hu $xr15, $xr27, $xr18
    \\23666770 vavg.wu $vr3, $vr17, $vr25
    \\31286774 xvavg.wu $xr17, $xr1, $xr10
    \\74c06770 vavg.du $vr20, $vr3, $vr16
    \\01fd6774 xvavg.du $xr1, $xr8, $xr31
    \\97406870 vavgr.b $vr23, $vr4, $vr16
    \\995a6874 xvavgr.b $xr25, $xr20, $xr22
    \\1ea66870 vavgr.h $vr30, $vr16, $vr9
    \\3db06874 xvavgr.h $xr29, $xr1, $xr12
    \\aa586970 vavgr.w $vr10, $vr5, $vr22
    \\f4446974 xvavgr.w $xr20, $xr7, $xr17
    \\26f76970 vavgr.d $vr6, $vr25, $vr29
    \\cbfa6974 xvavgr.d $xr11, $xr22, $xr30
    \\0f766a70 vavgr.bu $vr15, $vr16, $vr29
    \\68356a74 xvavgr.bu $xr8, $xr11, $xr13
    \\369d6a70 vavgr.hu $vr22, $vr9, $vr7
    \\d5e96a74 xvavgr.hu $xr21, $xr14, $xr26
    \\3a7b6b70 vavgr.wu $vr26, $vr25, $vr30
    \\a71f6b74 xvavgr.wu $xr7, $xr29, $xr7
    \\0dcd6b70 vavgr.du $vr13, $vr8, $vr19
    \\7e9d6b74 xvavgr.du $xr30, $xr11, $xr7
    \\a5407070 vmax.b $vr5, $vr5, $vr16
    \\6c777074 xvmax.b $xr12, $xr27, $xr29
    \\5cdc7070 vmax.h $vr28, $vr2, $vr23
    \\e3a77074 xvmax.h $xr3, $xr31, $xr9
    \\db107170 vmax.w $vr27, $vr6, $vr4
    \\0f267174 xvmax.w $xr15, $xr16, $xr9
    \\feec7170 vmax.d $vr30, $vr7, $vr27
    \\aed57174 xvmax.d $xr14, $xr13, $xr21
    \\115a7270 vmin.b $vr17, $vr16, $vr22
    \\eb6e7274 xvmin.b $xr11, $xr23, $xr27
    \\9bbe7270 vmin.h $vr27, $vr20, $vr15
    \\6bec7274 xvmin.h $xr11, $xr3, $xr27
    \\22717370 vmin.w $vr2, $vr9, $vr28
    \\54587374 xvmin.w $xr20, $xr2, $xr22
    \\37cd7370 vmin.d $vr23, $vr9, $vr19
    \\4cd57374 xvmin.d $xr12, $xr10, $xr21
    \\7a067470 vmax.bu $vr26, $vr19, $vr1
    \\b5347474 xvmax.bu $xr21, $xr5, $xr13
    \\ef847470 vmax.hu $vr15, $vr7, $vr1
    \\79a77474 xvmax.hu $xr25, $xr27, $xr9
    \\28177570 vmax.wu $vr8, $vr25, $vr5
    \\5a547574 xvmax.wu $xr26, $xr2, $xr21
    \\e4917570 vmax.du $vr4, $vr15, $vr4
    \\55d67574 xvmax.du $xr21, $xr18, $xr21
    \\55337670 vmin.bu $vr21, $vr26, $vr12
    \\7f587674 xvmin.bu $xr31, $xr3, $xr22
    \\e7ec7670 vmin.hu $vr7, $vr7, $vr27
    \\30997674 xvmin.hu $xr16, $xr9, $xr6
    \\37647770 vmin.wu $vr23, $vr1, $vr25
    \\505e7774 xvmin.wu $xr16, $xr18, $xr23
    \\c2a07770 vmin.du $vr2, $vr6, $vr8
    \\29b37774 xvmin.du $xr9, $xr25, $xr12
    \\f27e8470 vmul.b $vr18, $vr23, $vr31
    \\31528474 xvmul.b $xr17, $xr17, $xr20
    \\d9b48470 vmul.h $vr25, $vr6, $vr13
    \\5cdf8474 xvmul.h $xr28, $xr26, $xr23
    \\1d0d8570 vmul.w $vr29, $vr8, $vr3
    \\ce778574 xvmul.w $xr14, $xr30, $xr29
    \\b8958570 vmul.d $vr24, $vr13, $vr5
    \\ef9d8574 xvmul.d $xr15, $xr15, $xr7
    \\b57b8670 vmuh.b $vr21, $vr29, $vr30
    \\a1498674 xvmuh.b $xr1, $xr13, $xr18
    \\b3f68670 vmuh.h $vr19, $vr21, $vr29
    \\51ef8674 xvmuh.h $xr17, $xr26, $xr27
    \\7f3d8770 vmuh.w $vr31, $vr11, $vr15
    \\ab1e8774 xvmuh.w $xr11, $xr21, $xr7
    \\04f38770 vmuh.d $vr4, $vr24, $vr28
    \\5bd78774 xvmuh.d $xr27, $xr26, $xr21
    \\fe128870 vmuh.bu $vr30, $vr23, $vr4
    \\07758874 xvmuh.bu $xr7, $xr8, $xr29
    \\6da88870 vmuh.hu $vr13, $vr3, $vr10
    \\52fb8874 xvmuh.hu $xr18, $xr26, $xr30
    \\2b798970 vmuh.wu $vr11, $vr9, $vr30
    \\97078974 xvmuh.wu $xr23, $xr28, $xr1
    \\2c8e8970 vmuh.du $vr12, $vr17, $vr3
    \\e2ad8974 xvmuh.du $xr2, $xr15, $xr11
    \\d265a870 vmadd.b $vr18, $vr14, $vr25
    \\097aa874 xvmadd.b $xr9, $xr16, $xr30
    \\e1e8a870 vmadd.h $vr1, $vr7, $vr26
    \\7cb8a874 xvmadd.h $xr28, $xr3, $xr14
    \\5a18a970 vmadd.w $vr26, $vr2, $vr6
    \\7259a974 xvmadd.w $xr18, $xr11, $xr22
    \\da97a970 vmadd.d $vr26, $vr30, $vr5
    \\b0c4a974 xvmadd.d $xr16, $xr5, $xr17
    \\1d47aa70 vmsub.b $vr29, $vr24, $vr17
    \\db5eaa74 xvmsub.b $xr27, $xr22, $xr23
    \\eff7aa70 vmsub.h $vr15, $vr31, $vr29
    \\70feaa74 xvmsub.h $xr16, $xr19, $xr31
    \\7764ab70 vmsub.w $vr23, $vr3, $vr25
    \\e845ab74 xvmsub.w $xr8, $xr15, $xr17
    \\52edab70 vmsub.d $vr18, $vr10, $vr27
    \\58d6ab74 xvmsub.d $xr24, $xr18, $xr21
    \\2646e070 vdiv.b $vr6, $vr17, $vr17
    \\db4be074 xvdiv.b $xr27, $xr30, $xr18
    \\49d9e070 vdiv.h $vr9, $vr10, $vr22
    \\edf3e074 xvdiv.h $xr13, $xr31, $xr28
    \\bc53e170 vdiv.w $vr28, $vr29, $vr20
    \\4771e174 xvdiv.w $xr7, $xr10, $xr28
    \\e5cbe170 vdiv.d $vr5, $vr31, $vr18
    \\31cde174 xvdiv.d $xr17, $xr9, $xr19
    \\f038e270 vmod.b $vr16, $vr7, $vr14
    \\9244e274 xvmod.b $xr18, $xr4, $xr17
    \\81b6e270 vmod.h $vr1, $vr20, $vr13
    \\418ae274 xvmod.h $xr1, $xr18, $xr2
    \\d137e370 vmod.w $vr17, $vr30, $vr13
    \\524fe374 xvmod.w $xr18, $xr26, $xr19
    \\048ee370 vmod.d $vr4, $vr16, $vr3
    \\d78ce374 xvmod.d $xr23, $xr6, $xr3
    \\5e3ee470 vdiv.bu $vr30, $vr18, $vr15
    \\ce7fe474 xvdiv.bu $xr14, $xr30, $xr31
    \\dab7e470 vdiv.hu $vr26, $vr30, $vr13
    \\09c1e474 xvdiv.hu $xr9, $xr8, $xr16
    \\b02ce570 vdiv.wu $vr16, $vr5, $vr11
    \\ae6fe574 xvdiv.wu $xr14, $xr29, $xr27
    \\befbe570 vdiv.du $vr30, $vr29, $vr30
    \\30aee574 xvdiv.du $xr16, $xr17, $xr11
    \\e438e670 vmod.bu $vr4, $vr7, $vr14
    \\3478e674 xvmod.bu $xr20, $xr1, $xr30
    \\a9dce670 vmod.hu $vr9, $vr5, $vr23
    \\3988e674 xvmod.hu $xr25, $xr1, $xr2
    \\a720e770 vmod.wu $vr7, $vr5, $vr8
    \\c12ae774 xvmod.wu $xr1, $xr22, $xr10
    \\0bb3e770 vmod.du $vr11, $vr24, $vr12
    \\88c2e774 xvmod.du $xr8, $xr20, $xr16
    \\0462e870 vsll.b $vr4, $vr16, $vr24
    \\9370e874 xvsll.b $xr19, $xr4, $xr28
    \\91a6e870 vsll.h $vr17, $vr20, $vr9
    \\f7dce874 xvsll.h $xr23, $xr7, $xr23
    \\b13be970 vsll.w $vr17, $vr29, $vr14
    \\a155e974 xvsll.w $xr1, $xr13, $xr21
    \\6ec7e970 vsll.d $vr14, $vr27, $vr17
    \\d4c8e974 xvsll.d $xr20, $xr6, $xr18
    \\8757ea70 vsrl.b $vr7, $vr28, $vr21
    \\b21eea74 xvsrl.b $xr18, $xr21, $xr7
    \\f1f0ea70 vsrl.h $vr17, $vr7, $vr28
    \\92ceea74 xvsrl.h $xr18, $xr20, $xr19
    \\bc20eb70 vsrl.w $vr28, $vr5, $vr8
    \\1e57eb74 xvsrl.w $xr30, $xr24, $xr21
    \\9af5eb70 vsrl.d $vr26, $vr12, $vr29
    \\66d1eb74 xvsrl.d $xr6, $xr11, $xr20
    \\ab7bec70 vsra.b $vr11, $vr29, $vr30
    \\e764ec74 xvsra.b $xr7, $xr7, $xr25
    \\a793ec70 vsra.h $vr7, $vr29, $vr4
    \\a5a3ec74 xvsra.h $xr5, $xr29, $xr8
    \\050fed70 vsra.w $vr5, $vr24, $vr3
    \\a911ed74 xvsra.w $xr9, $xr13, $xr4
    \\6effed70 vsra.d $vr14, $vr27, $vr31
    \\4eeaed74 xvsra.d $xr14, $xr18, $xr26
    \\b71cee70 vrotr.b $vr23, $vr5, $vr7
    \\ad5aee74 xvrotr.b $xr13, $xr21, $xr22
    \\3a90ee70 vrotr.h $vr26, $vr1, $vr4
    \\67daee74 xvrotr.h $xr7, $xr19, $xr22
    \\cc6fef70 vrotr.w $vr12, $vr30, $vr27
    \\9f11ef74 xvrotr.w $xr31, $xr12, $xr4
    \\37d6ef70 vrotr.d $vr23, $vr17, $vr21
    \\79c5ef74 xvrotr.d $xr25, $xr11, $xr17
    \\761ff070 vsrlr.b $vr22, $vr27, $vr7
    \\7a40f074 xvsrlr.b $xr26, $xr3, $xr16
    \\2488f070 vsrlr.h $vr4, $vr1, $vr2
    \\59d2f074 xvsrlr.h $xr25, $xr18, $xr20
    \\b14ff170 vsrlr.w $vr17, $vr29, $vr19
    \\b01cf174 xvsrlr.w $xr16, $xr5, $xr7
    \\869cf170 vsrlr.d $vr6, $vr4, $vr7
    \\669bf174 xvsrlr.d $xr6, $xr27, $xr6
    \\ca5bf270 vsrar.b $vr10, $vr30, $vr22
    \\640af274 xvsrar.b $xr4, $xr19, $xr2
    \\e5dbf270 vsrar.h $vr5, $vr31, $vr22
    \\6fe4f274 xvsrar.h $xr15, $xr3, $xr25
    \\6435f370 vsrar.w $vr4, $vr11, $vr13
    \\cf45f374 xvsrar.w $xr15, $xr14, $xr17
    \\cc9df370 vsrar.d $vr12, $vr14, $vr7
    \\9485f374 xvsrar.d $xr20, $xr12, $xr1
    \\f50a0c71 vbitclr.b $vr21, $vr23, $vr2
    \\fc180c75 xvbitclr.b $xr28, $xr7, $xr6
    \\eeb10c71 vbitclr.h $vr14, $vr15, $vr12
    \\98b50c75 xvbitclr.h $xr24, $xr12, $xr13
    \\fe500d71 vbitclr.w $vr30, $vr7, $vr20
    \\86440d75 xvbitclr.w $xr6, $xr4, $xr17
    \\3aac0d71 vbitclr.d $vr26, $vr1, $vr11
    \\7de80d75 xvbitclr.d $xr29, $xr3, $xr26
    \\fb760e71 vbitset.b $vr27, $vr23, $vr29
    \\dc570e75 xvbitset.b $xr28, $xr30, $xr21
    \\bfcd0e71 vbitset.h $vr31, $vr13, $vr19
    \\f4c40e75 xvbitset.h $xr20, $xr7, $xr17
    \\73690f71 vbitset.w $vr19, $vr11, $vr26
    \\39250f75 xvbitset.w $xr25, $xr9, $xr9
    \\9ee00f71 vbitset.d $vr30, $vr4, $vr24
    \\389b0f75 xvbitset.d $xr24, $xr25, $xr6
    \\db371071 vbitrev.b $vr27, $vr30, $vr13
    \\a52f1075 xvbitrev.b $xr5, $xr29, $xr11
    \\5dde1071 vbitrev.h $vr29, $vr18, $vr23
    \\2cbb1075 xvbitrev.h $xr12, $xr25, $xr14
    \\d9341171 vbitrev.w $vr25, $vr6, $vr13
    \\071b1175 xvbitrev.w $xr7, $xr24, $xr6
    \\43af1171 vbitrev.d $vr3, $vr26, $vr11
    \\0a921175 xvbitrev.d $xr10, $xr16, $xr4
    \\a1331671 vpackev.b $vr1, $vr29, $vr12
    \\b5531675 xvpackev.b $xr21, $xr29, $xr20
    \\02a51671 vpackev.h $vr2, $vr8, $vr9
    \\ffdb1675 xvpackev.h $xr31, $xr31, $xr22
    \\6a1d1771 vpackev.w $vr10, $vr11, $vr7
    \\b64d1775 xvpackev.w $xr22, $xr13, $xr19
    \\468e1771 vpackev.d $vr6, $vr18, $vr3
    \\2dc21775 xvpackev.d $xr13, $xr17, $xr16
    \\f55c1871 vpackod.b $vr21, $vr7, $vr23
    \\24371875 xvpackod.b $xr4, $xr25, $xr13
    \\33901871 vpackod.h $vr19, $vr1, $vr4
    \\94e01875 xvpackod.h $xr20, $xr4, $xr24
    \\283d1971 vpackod.w $vr8, $vr9, $vr15
    \\2d0a1975 xvpackod.w $xr13, $xr17, $xr2
    \\f9d41971 vpackod.d $vr25, $vr7, $vr21
    \\2d901975 xvpackod.d $xr13, $xr1, $xr4
    \\29251a71 vilvl.b $vr9, $vr9, $vr9
    \\7d491a75 xvilvl.b $xr29, $xr11, $xr18
    \\32ba1a71 vilvl.h $vr18, $vr17, $vr14
    \\3fce1a75 xvilvl.h $xr31, $xr17, $xr19
    \\9c541b71 vilvl.w $vr28, $vr4, $vr21
    \\4f571b75 xvilvl.w $xr15, $xr26, $xr21
    \\43d21b71 vilvl.d $vr3, $vr18, $vr20
    \\36ff1b75 xvilvl.d $xr22, $xr25, $xr31
    \\a2791c71 vilvh.b $vr2, $vr13, $vr30
    \\df341c75 xvilvh.b $xr31, $xr6, $xr13
    \\d0f01c71 vilvh.h $vr16, $vr6, $vr28
    \\50d21c75 xvilvh.h $xr16, $xr18, $xr20
    \\54381d71 vilvh.w $vr20, $vr2, $vr14
    \\1f3a1d75 xvilvh.w $xr31, $xr16, $xr14
    \\2ab61d71 vilvh.d $vr10, $vr17, $vr13
    \\54b11d75 xvilvh.d $xr20, $xr10, $xr12
    \\51411e71 vpickev.b $vr17, $vr10, $vr16
    \\35491e75 xvpickev.b $xr21, $xr9, $xr18
    \\5ed91e71 vpickev.h $vr30, $vr10, $vr22
    \\17ab1e75 xvpickev.h $xr23, $xr24, $xr10
    \\21641f71 vpickev.w $vr1, $vr1, $vr25
    \\680a1f75 xvpickev.w $xr8, $xr19, $xr2
    \\d5b81f71 vpickev.d $vr21, $vr6, $vr14
    \\d9b61f75 xvpickev.d $xr25, $xr22, $xr13
    \\a22f2071 vpickod.b $vr2, $vr29, $vr11
    \\b8092075 xvpickod.b $xr24, $xr13, $xr2
    \\13ff2071 vpickod.h $vr19, $vr24, $vr31
    \\6be82075 xvpickod.h $xr11, $xr3, $xr26
    \\1d392171 vpickod.w $vr29, $vr8, $vr14
    \\18262175 xvpickod.w $xr24, $xr16, $xr9
    \\19892171 vpickod.d $vr25, $vr8, $vr2
    \\91f82175 xvpickod.d $xr17, $xr4, $xr30
    \\1a7b2e71 vsigncov.b $vr26, $vr24, $vr30
    \\af7c2e75 xvsigncov.b $xr15, $xr5, $xr31
    \\1bd12e71 vsigncov.h $vr27, $vr8, $vr20
    \\97882e75 xvsigncov.h $xr23, $xr4, $xr2
    \\d43d2f71 vsigncov.w $vr20, $vr14, $vr15
    \\e4702f75 xvsigncov.w $xr4, $xr7, $xr28
    \\82c52f71 vsigncov.d $vr2, $vr12, $vr17
    \\85b02f75 xvsigncov.d $xr5, $xr4, $xr12
    \\af582271 vreplve.b $vr15, $vr5, $r22
    \\ee512275 xvreplve.b $xr14, $xr15, $r20
    \\a9ce2271 vreplve.h $vr9, $vr21, $r19
    \\d6b12275 xvreplve.h $xr22, $xr14, $r12
    \\19472371 vreplve.w $vr25, $vr24, $r17
    \\bb7c2375 xvreplve.w $xr27, $xr5, $r31
    \\0a972371 vreplve.d $vr10, $vr24, $r5
    \\08922375 xvreplve.d $xr8, $xr16, $r4
    \\b12b1e70 vaddwev.h.b $vr17, $vr29, $vr10
    \\3a521e74 xvaddwev.h.b $xr26, $xr17, $xr20
    \\9ca51e70 vaddwev.w.h $vr28, $vr12, $vr9
    \\89da1e74 xvaddwev.w.h $xr9, $xr20, $xr22
    \\785e1f70 vaddwev.d.w $vr24, $vr19, $vr23
    \\f3541f74 xvaddwev.d.w $xr19, $xr7, $xr21
    \\29a31f70 vaddwev.q.d $vr9, $vr25, $vr8
    \\e7a31f74 xvaddwev.q.d $xr7, $xr31, $xr8
    \\b17a2070 vsubwev.h.b $vr17, $vr21, $vr30
    \\a75b2074 xvsubwev.h.b $xr7, $xr29, $xr22
    \\a28a2070 vsubwev.w.h $vr2, $vr21, $vr2
    \\21a52074 xvsubwev.w.h $xr1, $xr9, $xr9
    \\2e502170 vsubwev.d.w $vr14, $vr1, $vr20
    \\82202174 xvsubwev.d.w $xr2, $xr4, $xr8
    \\328d2170 vsubwev.q.d $vr18, $vr9, $vr3
    \\79f82174 xvsubwev.q.d $xr25, $xr3, $xr30
    \\d6482270 vaddwod.h.b $vr22, $vr6, $vr18
    \\a8322274 xvaddwod.h.b $xr8, $xr21, $xr12
    \\10b22270 vaddwod.w.h $vr16, $vr16, $vr12
    \\67ad2274 xvaddwod.w.h $xr7, $xr11, $xr11
    \\10172370 vaddwod.d.w $vr16, $vr24, $vr5
    \\9b0f2374 xvaddwod.d.w $xr27, $xr28, $xr3
    \\9abc2370 vaddwod.q.d $vr26, $vr4, $vr15
    \\7ad32374 xvaddwod.q.d $xr26, $xr27, $xr20
    \\3b672470 vsubwod.h.b $vr27, $vr25, $vr25
    \\e7392474 xvsubwod.h.b $xr7, $xr15, $xr14
    \\38b52470 vsubwod.w.h $vr24, $vr9, $vr13
    \\bab02474 xvsubwod.w.h $xr26, $xr5, $xr12
    \\a56e2570 vsubwod.d.w $vr5, $vr21, $vr27
    \\74292574 xvsubwod.d.w $xr20, $xr11, $xr10
    \\32e32570 vsubwod.q.d $vr18, $vr25, $vr24
    \\db9b2574 xvsubwod.q.d $xr27, $xr30, $xr6
    \\ae322e70 vaddwev.h.bu $vr14, $vr21, $vr12
    \\933c2e74 xvaddwev.h.bu $xr19, $xr4, $xr15
    \\7d8d2e70 vaddwev.w.hu $vr29, $vr11, $vr3
    \\72b82e74 xvaddwev.w.hu $xr18, $xr3, $xr14
    \\73422f70 vaddwev.d.wu $vr19, $vr19, $vr16
    \\db3e2f74 xvaddwev.d.wu $xr27, $xr22, $xr15
    \\6ae72f70 vaddwev.q.du $vr10, $vr27, $vr25
    \\61a82f74 xvaddwev.q.du $xr1, $xr3, $xr10
    \\c75b3070 vsubwev.h.bu $vr7, $vr30, $vr22
    \\745c3074 xvsubwev.h.bu $xr20, $xr3, $xr23
    \\0ae23070 vsubwev.w.hu $vr10, $vr16, $vr24
    \\f9ae3074 xvsubwev.w.hu $xr25, $xr23, $xr11
    \\aa173170 vsubwev.d.wu $vr10, $vr29, $vr5
    \\88593174 xvsubwev.d.wu $xr8, $xr12, $xr22
    \\78b13170 vsubwev.q.du $vr24, $vr11, $vr12
    \\9eac3174 xvsubwev.q.du $xr30, $xr4, $xr11
    \\f74d3270 vaddwod.h.bu $vr23, $vr15, $vr19
    \\d4773274 xvaddwod.h.bu $xr20, $xr30, $xr29
    \\dffa3270 vaddwod.w.hu $vr31, $vr22, $vr30
    \\e9c53274 xvaddwod.w.hu $xr9, $xr15, $xr17
    \\5a3d3370 vaddwod.d.wu $vr26, $vr10, $vr15
    \\0b353374 xvaddwod.d.wu $xr11, $xr8, $xr13
    \\dfe33370 vaddwod.q.du $vr31, $vr30, $vr24
    \\3da23374 xvaddwod.q.du $xr29, $xr17, $xr8
    \\836d3470 vsubwod.h.bu $vr3, $vr12, $vr27
    \\2c303474 xvsubwod.h.bu $xr12, $xr1, $xr12
    \\b6cd3470 vsubwod.w.hu $vr22, $vr13, $vr19
    \\4d9f3474 xvsubwod.w.hu $xr13, $xr26, $xr7
    \\78323570 vsubwod.d.wu $vr24, $vr19, $vr12
    \\ba493574 xvsubwod.d.wu $xr26, $xr13, $xr18
    \\65cf3570 vsubwod.q.du $vr5, $vr27, $vr19
    \\d3983574 xvsubwod.q.du $xr19, $xr6, $xr6
    \\233f3e70 vaddwev.h.bu.b $vr3, $vr25, $vr15
    \\9d2b3e74 xvaddwev.h.bu.b $xr29, $xr28, $xr10
    \\3aa03e70 vaddwev.w.hu.h $vr26, $vr1, $vr8
    \\51c83e74 xvaddwev.w.hu.h $xr17, $xr2, $xr18
    \\662a3f70 vaddwev.d.wu.w $vr6, $vr19, $vr10
    \\3f543f74 xvaddwev.d.wu.w $xr31, $xr1, $xr21
    \\5bbb3f70 vaddwev.q.du.d $vr27, $vr26, $vr14
    \\63ca3f74 xvaddwev.q.du.d $xr3, $xr19, $xr18
    \\4a4b4070 vaddwod.h.bu.b $vr10, $vr26, $vr18
    \\630d4074 xvaddwod.h.bu.b $xr3, $xr11, $xr3
    \\09934070 vaddwod.w.hu.h $vr9, $vr24, $vr4
    \\7d8d4074 xvaddwod.w.hu.h $xr29, $xr11, $xr3
    \\a1564170 vaddwod.d.wu.w $vr1, $vr21, $vr21
    \\85604174 xvaddwod.d.wu.w $xr5, $xr4, $xr24
    \\bbba4170 vaddwod.q.du.d $vr27, $vr21, $vr14
    \\e8a24174 xvaddwod.q.du.d $xr8, $xr23, $xr8
    \\307b9070 vmulwev.h.b $vr16, $vr25, $vr30
    \\71659074 xvmulwev.h.b $xr17, $xr11, $xr25
    \\afb19070 vmulwev.w.h $vr15, $vr13, $vr12
    \\4bff9074 xvmulwev.w.h $xr11, $xr26, $xr31
    \\cb169170 vmulwev.d.w $vr11, $vr22, $vr5
    \\104a9174 xvmulwev.d.w $xr16, $xr16, $xr18
    \\1a8f9170 vmulwev.q.d $vr26, $vr24, $vr3
    \\97fa9174 xvmulwev.q.d $xr23, $xr20, $xr30
    \\c2659270 vmulwod.h.b $vr2, $vr14, $vr25
    \\db329274 xvmulwod.h.b $xr27, $xr22, $xr12
    \\3ce89270 vmulwod.w.h $vr28, $vr1, $vr26
    \\6d8f9274 xvmulwod.w.h $xr13, $xr27, $xr3
    \\fd7d9370 vmulwod.d.w $vr29, $vr15, $vr31
    \\b2069374 xvmulwod.d.w $xr18, $xr21, $xr1
    \\91dd9370 vmulwod.q.d $vr17, $vr12, $vr23
    \\41939374 xvmulwod.q.d $xr1, $xr26, $xr4
    \\ce3b9870 vmulwev.h.bu $vr14, $vr30, $vr14
    \\be209874 xvmulwev.h.bu $xr30, $xr5, $xr8
    \\d8d49870 vmulwev.w.hu $vr24, $vr6, $vr21
    \\cd9a9874 xvmulwev.w.hu $xr13, $xr22, $xr6
    \\eb349970 vmulwev.d.wu $vr11, $vr7, $vr13
    \\2e2a9974 xvmulwev.d.wu $xr14, $xr17, $xr10
    \\a98b9970 vmulwev.q.du $vr9, $vr29, $vr2
    \\50e19974 xvmulwev.q.du $xr16, $xr10, $xr24
    \\44559a70 vmulwod.h.bu $vr4, $vr10, $vr21
    \\257b9a74 xvmulwod.h.bu $xr5, $xr25, $xr30
    \\c68b9a70 vmulwod.w.hu $vr6, $vr30, $vr2
    \\f9859a74 xvmulwod.w.hu $xr25, $xr15, $xr1
    \\137a9b70 vmulwod.d.wu $vr19, $vr16, $vr30
    \\5a2c9b74 xvmulwod.d.wu $xr26, $xr2, $xr11
    \\e4989b70 vmulwod.q.du $vr4, $vr7, $vr6
    \\eccc9b74 xvmulwod.q.du $xr12, $xr7, $xr19
    \\885ea070 vmulwev.h.bu.b $vr8, $vr20, $vr23
    \\9046a074 xvmulwev.h.bu.b $xr16, $xr20, $xr17
    \\e899a070 vmulwev.w.hu.h $vr8, $vr15, $vr6
    \\3db5a074 xvmulwev.w.hu.h $xr29, $xr9, $xr13
    \\c667a170 vmulwev.d.wu.w $vr6, $vr30, $vr25
    \\5e55a174 xvmulwev.d.wu.w $xr30, $xr10, $xr21
    \\f2efa170 vmulwev.q.du.d $vr18, $vr31, $vr27
    \\12f2a174 xvmulwev.q.du.d $xr18, $xr16, $xr28
    \\0976a270 vmulwod.h.bu.b $vr9, $vr16, $vr29
    \\cd7fa274 xvmulwod.h.bu.b $xr13, $xr30, $xr31
    \\cbcaa270 vmulwod.w.hu.h $vr11, $vr22, $vr18
    \\f98fa274 xvmulwod.w.hu.h $xr25, $xr31, $xr3
    \\9023a370 vmulwod.d.wu.w $vr16, $vr28, $vr8
    \\4d1ca374 xvmulwod.d.wu.w $xr13, $xr2, $xr7
    \\bfe8a370 vmulwod.q.du.d $vr31, $vr5, $vr26
    \\bac5a374 xvmulwod.q.du.d $xr26, $xr13, $xr17
    \\3a66ac70 vmaddwev.h.b $vr26, $vr17, $vr25
    \\490bac74 xvmaddwev.h.b $xr9, $xr26, $xr2
    \\d6a3ac70 vmaddwev.w.h $vr22, $vr30, $vr8
    \\3df0ac74 xvmaddwev.w.h $xr29, $xr1, $xr28
    \\b033ad70 vmaddwev.d.w $vr16, $vr29, $vr12
    \\4f23ad74 xvmaddwev.d.w $xr15, $xr26, $xr8
    \\d7d1ad70 vmaddwev.q.d $vr23, $vr14, $vr20
    \\dcb8ad74 xvmaddwev.q.d $xr28, $xr6, $xr14
    \\262fae70 vmaddwod.h.b $vr6, $vr25, $vr11
    \\2579ae74 xvmaddwod.h.b $xr5, $xr9, $xr30
    \\5cc7ae70 vmaddwod.w.h $vr28, $vr26, $vr17
    \\a5e2ae74 xvmaddwod.w.h $xr5, $xr21, $xr24
    \\3445af70 vmaddwod.d.w $vr20, $vr9, $vr17
    \\5214af74 xvmaddwod.d.w $xr18, $xr2, $xr5
    \\339baf70 vmaddwod.q.d $vr19, $vr25, $vr6
    \\e1ecaf74 xvmaddwod.q.d $xr1, $xr7, $xr27
    \\9e17b470 vmaddwev.h.bu $vr30, $vr28, $vr5
    \\bb0cb474 xvmaddwev.h.bu $xr27, $xr5, $xr3
    \\2cd1b470 vmaddwev.w.hu $vr12, $vr9, $vr20
    \\3792b474 xvmaddwev.w.hu $xr23, $xr17, $xr4
    \\1d5eb570 vmaddwev.d.wu $vr29, $vr16, $vr23
    \\6f7cb574 xvmaddwev.d.wu $xr15, $xr3, $xr31
    \\78cab570 vmaddwev.q.du $vr24, $vr19, $vr18
    \\3caab574 xvmaddwev.q.du $xr28, $xr17, $xr10
    \\411fb670 vmaddwod.h.bu $vr1, $vr26, $vr7
    \\ee78b674 xvmaddwod.h.bu $xr14, $xr7, $xr30
    \\76e8b670 vmaddwod.w.hu $vr22, $vr3, $vr26
    \\fb9db674 xvmaddwod.w.hu $xr27, $xr15, $xr7
    \\423ab770 vmaddwod.d.wu $vr2, $vr18, $vr14
    \\111ab774 xvmaddwod.d.wu $xr17, $xr16, $xr6
    \\7fffb770 vmaddwod.q.du $vr31, $vr27, $vr31
    \\6aa9b774 xvmaddwod.q.du $xr10, $xr11, $xr10
    \\6d48bc70 vmaddwev.h.bu.b $vr13, $vr3, $vr18
    \\ea59bc74 xvmaddwev.h.bu.b $xr10, $xr15, $xr22
    \\77b0bc70 vmaddwev.w.hu.h $vr23, $vr3, $vr12
    \\c396bc74 xvmaddwev.w.hu.h $xr3, $xr22, $xr5
    \\c436bd70 vmaddwev.d.wu.w $vr4, $vr22, $vr13
    \\f661bd74 xvmaddwev.d.wu.w $xr22, $xr15, $xr24
    \\5fefbd70 vmaddwev.q.du.d $vr31, $vr26, $vr27
    \\a4bebd74 xvmaddwev.q.du.d $xr4, $xr21, $xr15
    \\8137be70 vmaddwod.h.bu.b $vr1, $vr28, $vr13
    \\f742be74 xvmaddwod.h.bu.b $xr23, $xr23, $xr16
    \\48cdbe70 vmaddwod.w.hu.h $vr8, $vr10, $vr19
    \\e4e5be74 xvmaddwod.w.hu.h $xr4, $xr15, $xr25
    \\8173bf70 vmaddwod.d.wu.w $vr1, $vr28, $vr28
    \\1a1fbf74 xvmaddwod.d.wu.w $xr26, $xr24, $xr7
    \\9d96bf70 vmaddwod.q.du.d $vr29, $vr20, $vr5
    \\aab6bf74 xvmaddwod.q.du.d $xr10, $xr21, $xr13
    \\5e625470 vhaddw.h.b $vr30, $vr18, $vr24
    \\ea2f5474 xvhaddw.h.b $xr10, $xr31, $xr11
    \\b9c95470 vhaddw.w.h $vr25, $vr13, $vr18
    \\76a45474 xvhaddw.w.h $xr22, $xr3, $xr9
    \\e7345570 vhaddw.d.w $vr7, $vr7, $vr13
    \\982c5574 xvhaddw.d.w $xr24, $xr4, $xr11
    \\eaa75570 vhaddw.q.d $vr10, $vr31, $vr9
    \\13e25574 xvhaddw.q.d $xr19, $xr16, $xr24
    \\753d5670 vhsubw.h.b $vr21, $vr11, $vr15
    \\bb0d5674 xvhsubw.h.b $xr27, $xr13, $xr3
    \\a4d05670 vhsubw.w.h $vr4, $vr5, $vr20
    \\a4d85674 xvhsubw.w.h $xr4, $xr5, $xr22
    \\f51a5770 vhsubw.d.w $vr21, $vr23, $vr6
    \\e6345774 xvhsubw.d.w $xr6, $xr7, $xr13
    \\62bf5770 vhsubw.q.d $vr2, $vr27, $vr15
    \\f38e5774 xvhsubw.q.d $xr19, $xr23, $xr3
    \\04095870 vhaddw.hu.bu $vr4, $vr8, $vr2
    \\86385874 xvhaddw.hu.bu $xr6, $xr4, $xr14
    \\2e8f5870 vhaddw.wu.hu $vr14, $vr25, $vr3
    \\cbef5874 xvhaddw.wu.hu $xr11, $xr30, $xr27
    \\ce475970 vhaddw.du.wu $vr14, $vr30, $vr17
    \\a51e5974 xvhaddw.du.wu $xr5, $xr21, $xr7
    \\b9ec5970 vhaddw.qu.du $vr25, $vr5, $vr27
    \\b7c15974 xvhaddw.qu.du $xr23, $xr13, $xr16
    \\cb3b5a70 vhsubw.hu.bu $vr11, $vr30, $vr14
    \\34605a74 xvhsubw.hu.bu $xr20, $xr1, $xr24
    \\8dde5a70 vhsubw.wu.hu $vr13, $vr20, $vr23
    \\4beb5a74 xvhsubw.wu.hu $xr11, $xr26, $xr26
    \\c8525b70 vhsubw.du.wu $vr8, $vr22, $vr20
    \\31245b74 xvhsubw.du.wu $xr17, $xr1, $xr9
    \\ebac5b70 vhsubw.qu.du $vr11, $vr7, $vr11
    \\aabe5b74 xvhsubw.qu.du $xr10, $xr21, $xr15
    \\44b6f470 vsrln.b.h $vr4, $vr18, $vr13
    \\27aef474 xvsrln.b.h $xr7, $xr17, $xr11
    \\5a6df570 vsrln.h.w $vr26, $vr10, $vr27
    \\845ef574 xvsrln.h.w $xr4, $xr20, $xr23
    \\26e5f570 vsrln.w.d $vr6, $vr9, $vr25
    \\b2abf574 xvsrln.w.d $xr18, $xr29, $xr10
    \\12b1f670 vsran.b.h $vr18, $vr8, $vr12
    \\34c6f674 xvsran.b.h $xr20, $xr17, $xr17
    \\655ef770 vsran.h.w $vr5, $vr19, $vr23
    \\c747f774 xvsran.h.w $xr7, $xr30, $xr17
    \\f7eef770 vsran.w.d $vr23, $vr23, $vr27
    \\feccf774 xvsran.w.d $xr30, $xr7, $xr19
    \\3fd4f870 vsrlrn.b.h $vr31, $vr1, $vr21
    \\f6e4f874 xvsrlrn.b.h $xr22, $xr7, $xr25
    \\a320f970 vsrlrn.h.w $vr3, $vr5, $vr8
    \\703af974 xvsrlrn.h.w $xr16, $xr19, $xr14
    \\77adf970 vsrlrn.w.d $vr23, $vr11, $vr11
    \\c3f3f974 xvsrlrn.w.d $xr3, $xr30, $xr28
    \\2cbdfa70 vsrarn.b.h $vr12, $vr9, $vr15
    \\9dbcfa74 xvsrarn.b.h $xr29, $xr4, $xr15
    \\b820fb70 vsrarn.h.w $vr24, $vr5, $vr8
    \\7d4afb74 xvsrarn.h.w $xr29, $xr19, $xr18
    \\528efb70 vsrarn.w.d $vr18, $vr18, $vr3
    \\d2a7fb74 xvsrarn.w.d $xr18, $xr30, $xr9
    \\c6e3fc70 vssrln.b.h $vr6, $vr30, $vr24
    \\7daffc74 xvssrln.b.h $xr29, $xr27, $xr11
    \\b410fd70 vssrln.h.w $vr20, $vr5, $vr4
    \\7e07fd74 xvssrln.h.w $xr30, $xr27, $xr1
    \\caf6fd70 vssrln.w.d $vr10, $vr22, $vr29
    \\0ce5fd74 xvssrln.w.d $xr12, $xr8, $xr25
    \\93edfe70 vssran.b.h $vr19, $vr12, $vr27
    \\c6d0fe74 xvssran.b.h $xr6, $xr6, $xr20
    \\520fff70 vssran.h.w $vr18, $vr26, $vr3
    \\4f34ff74 xvssran.h.w $xr15, $xr2, $xr13
    \\46fbff70 vssran.w.d $vr6, $vr26, $vr30
    \\df96ff74 xvssran.w.d $xr31, $xr22, $xr5
    \\2adb0071 vssrlrn.b.h $vr10, $vr25, $vr22
    \\1cfb0075 xvssrlrn.b.h $xr28, $xr24, $xr30
    \\8d4e0171 vssrlrn.h.w $vr13, $vr20, $vr19
    \\55670175 xvssrlrn.h.w $xr21, $xr26, $xr25
    \\c19c0171 vssrlrn.w.d $vr1, $vr6, $vr7
    \\ee890175 xvssrlrn.w.d $xr14, $xr15, $xr2
    \\25b60271 vssrarn.b.h $vr5, $vr17, $vr13
    \\64b60275 xvssrarn.b.h $xr4, $xr19, $xr13
    \\66450371 vssrarn.h.w $vr6, $vr11, $vr17
    \\25210375 xvssrarn.h.w $xr5, $xr9, $xr8
    \\d3af0371 vssrarn.w.d $vr19, $vr30, $vr11
    \\a2ea0375 xvssrarn.w.d $xr2, $xr21, $xr26
    \\02db0471 vssrln.bu.h $vr2, $vr24, $vr22
    \\bab40475 xvssrln.bu.h $xr26, $xr5, $xr13
    \\1f520571 vssrln.hu.w $vr31, $vr16, $vr20
    \\04320575 xvssrln.hu.w $xr4, $xr16, $xr12
    \\aed30571 vssrln.wu.d $vr14, $vr29, $vr20
    \\fece0575 xvssrln.wu.d $xr30, $xr23, $xr19
    \\d9e50671 vssran.bu.h $vr25, $vr14, $vr25
    \\0af60675 xvssran.bu.h $xr10, $xr16, $xr29
    \\6f770771 vssran.hu.w $vr15, $vr27, $vr29
    \\fc3a0775 xvssran.hu.w $xr28, $xr23, $xr14
    \\db910771 vssran.wu.d $vr27, $vr14, $vr4
    \\93f40775 xvssran.wu.d $xr19, $xr4, $xr29
    \\3fae0871 vssrlrn.bu.h $vr31, $vr17, $vr11
    \\31ba0875 xvssrlrn.bu.h $xr17, $xr17, $xr14
    \\ae070971 vssrlrn.hu.w $vr14, $vr29, $vr1
    \\cb0b0975 xvssrlrn.hu.w $xr11, $xr30, $xr2
    \\0ad30971 vssrlrn.wu.d $vr10, $vr24, $vr20
    \\dde10975 xvssrlrn.wu.d $xr29, $xr14, $xr24
    \\8dae0a71 vssrarn.bu.h $vr13, $vr20, $vr11
    \\59ab0a75 xvssrarn.bu.h $xr25, $xr26, $xr10
    \\7d760b71 vssrarn.hu.w $vr29, $vr19, $vr29
    \\03110b75 xvssrarn.hu.w $xr3, $xr8, $xr4
    \\fca10b71 vssrarn.wu.d $vr28, $vr15, $vr8
    \\91b70b75 xvssrarn.wu.d $xr17, $xr28, $xr13
    \\024e4073 vsrlni.b.h $vr2, $vr16, 3
    \\d15f4077 xvsrlni.b.h $xr17, $xr30, 7
    \\52e54073 vsrlni.h.w $vr18, $vr10, 25
    \\1f914077 xvsrlni.h.w $xr31, $xr8, 4
    \\1ebf4173 vsrlni.w.d $vr30, $vr24, 47
    \\5cd64177 xvsrlni.w.d $xr28, $xr18, 53
    \\53ab4273 vsrlni.d.q $vr19, $vr26, 42
    \\a8ae4377 xvsrlni.d.q $xr8, $xr21, 107
    \\93484473 vsrlrni.b.h $vr19, $vr4, 2
    \\24524477 xvsrlrni.b.h $xr4, $xr17, 4
    \\a4f74473 vsrlrni.h.w $vr4, $vr29, 29
    \\41bd4477 xvsrlrni.h.w $xr1, $xr10, 15
    \\580d4573 vsrlrni.w.d $vr24, $vr10, 3
    \\cb204577 xvsrlrni.w.d $xr11, $xr6, 8
    \\afcf4773 vsrlrni.d.q $vr15, $vr29, 115
    \\3b964777 xvsrlrni.d.q $xr27, $xr17, 101
    \\855d4873 vssrlni.b.h $vr5, $vr12, 7
    \\42414877 xvssrlni.b.h $xr2, $xr10, 0
    \\afd34873 vssrlni.h.w $vr15, $vr29, 20
    \\6afd4877 xvssrlni.h.w $xr10, $xr11, 31
    \\c5f34973 vssrlni.w.d $vr5, $vr30, 60
    \\fd644977 xvssrlni.w.d $xr29, $xr7, 25
    \\8a3f4a73 vssrlni.d.q $vr10, $vr28, 15
    \\67694b77 xvssrlni.d.q $xr7, $xr11, 90
    \\1d424c73 vssrlni.bu.h $vr29, $vr16, 0
    \\a65a4c77 xvssrlni.bu.h $xr6, $xr21, 6
    \\b2be4c73 vssrlni.hu.w $vr18, $vr21, 15
    \\e78f4c77 xvssrlni.hu.w $xr7, $xr31, 3
    \\959c4d73 vssrlni.wu.d $vr21, $vr4, 39
    \\78a34d77 xvssrlni.wu.d $xr24, $xr27, 40
    \\bf1b4f73 vssrlni.du.q $vr31, $vr29, 70
    \\dc894e77 xvssrlni.du.q $xr28, $xr14, 34
    \\eb7a5073 vssrlrni.b.h $vr11, $vr23, 14
    \\6e545077 xvssrlrni.b.h $xr14, $xr3, 5
    \\88cf5073 vssrlrni.h.w $vr8, $vr28, 19
    \\e4b25077 xvssrlrni.h.w $xr4, $xr23, 12
    \\c9785173 vssrlrni.w.d $vr9, $vr6, 30
    \\d1965177 xvssrlrni.w.d $xr17, $xr22, 37
    \\3a7d5373 vssrlrni.d.q $vr26, $vr9, 95
    \\da765277 xvssrlrni.d.q $xr26, $xr22, 29
    \\335e5473 vssrlrni.bu.h $vr19, $vr17, 7
    \\aa575477 xvssrlrni.bu.h $xr10, $xr29, 5
    \\16c55473 vssrlrni.hu.w $vr22, $vr8, 17
    \\a5965477 xvssrlrni.hu.w $xr5, $xr21, 5
    \\6fe05573 vssrlrni.wu.d $vr15, $vr3, 56
    \\3e265577 xvssrlrni.wu.d $xr30, $xr17, 9
    \\d12f5673 vssrlrni.du.q $vr17, $vr30, 11
    \\81225777 xvssrlrni.du.q $xr1, $xr20, 72
    \\32755873 vsrani.b.h $vr18, $vr9, 13
    \\7a4a5877 xvsrani.b.h $xr26, $xr19, 2
    \\46b15873 vsrani.h.w $vr6, $vr10, 12
    \\c8c45877 xvsrani.h.w $xr8, $xr6, 17
    \\580e5973 vsrani.w.d $vr24, $vr18, 3
    \\464f5977 xvsrani.w.d $xr6, $xr26, 19
    \\5dd85b73 vsrani.d.q $vr29, $vr2, 118
    \\3e8b5b77 xvsrani.d.q $xr30, $xr25, 98
    \\c17f5c73 vsrarni.b.h $vr1, $vr30, 15
    \\c2485c77 xvsrarni.b.h $xr2, $xr6, 2
    \\32df5c73 vsrarni.h.w $vr18, $vr25, 23
    \\cbfa5c77 xvsrarni.h.w $xr11, $xr22, 30
    \\5a945d73 vsrarni.w.d $vr26, $vr2, 37
    \\715b5d77 xvsrarni.w.d $xr17, $xr27, 22
    \\34ab5e73 vsrarni.d.q $vr20, $vr25, 42
    \\84be5f77 xvsrarni.d.q $xr4, $xr20, 111
    \\c87a6073 vssrani.b.h $vr8, $vr22, 14
    \\32636077 xvssrani.b.h $xr18, $xr25, 8
    \\fabe6073 vssrani.h.w $vr26, $vr23, 15
    \\09ba6077 xvssrani.h.w $xr9, $xr16, 14
    \\7cfe6173 vssrani.w.d $vr28, $vr19, 63
    \\49646177 xvssrani.w.d $xr9, $xr2, 25
    \\f4366273 vssrani.d.q $vr20, $vr23, 13
    \\f3b96277 xvssrani.d.q $xr19, $xr15, 46
    \\ab406473 vssrani.bu.h $vr11, $vr5, 0
    \\14766477 xvssrani.bu.h $xr20, $xr16, 13
    \\f1c16473 vssrani.hu.w $vr17, $vr15, 16
    \\5c876477 xvssrani.hu.w $xr28, $xr26, 1
    \\83586573 vssrani.wu.d $vr3, $vr4, 22
    \\b37a6577 xvssrani.wu.d $xr19, $xr21, 30
    \\b4346673 vssrani.du.q $vr20, $vr5, 13
    \\ca296677 xvssrani.du.q $xr10, $xr14, 10
    \\77616873 vssrarni.b.h $vr23, $vr11, 8
    \\797e6877 xvssrarni.b.h $xr25, $xr19, 15
    \\a3aa6873 vssrarni.h.w $vr3, $vr21, 10
    \\2dbd6877 xvssrarni.h.w $xr13, $xr9, 15
    \\06ea6973 vssrarni.w.d $vr6, $vr16, 58
    \\62d16977 xvssrarni.w.d $xr2, $xr11, 52
    \\8fdd6a73 vssrarni.d.q $vr15, $vr12, 55
    \\f72b6a77 xvssrarni.d.q $xr23, $xr31, 10
    \\05526c73 vssrarni.bu.h $vr5, $vr16, 4
    \\057b6c77 xvssrarni.bu.h $xr5, $xr24, 14
    \\118b6c73 vssrarni.hu.w $vr17, $vr24, 2
    \\01e96c77 xvssrarni.hu.w $xr1, $xr8, 26
    \\3d4a6d73 vssrarni.wu.d $vr29, $vr17, 18
    \\a3996d77 xvssrarni.wu.d $xr3, $xr13, 38
    \\d04d6e73 vssrarni.du.q $vr16, $vr14, 19
    \\c2ea6e77 xvssrarni.du.q $xr2, $xr22, 58
    \\2a112671 vand.v $vr10, $vr9, $vr4
    \\92232675 xvand.v $xr18, $xr28, $xr8
    \\ee8d2671 vor.v $vr14, $vr15, $vr3
    \\1eb12675 xvor.v $xr30, $xr8, $xr12
    \\6a7d2771 vxor.v $vr10, $vr11, $vr31
    \\9e1e2775 xvxor.v $xr30, $xr20, $xr7
    \\c2b42771 vnor.v $vr2, $vr6, $vr13
    \\b38a2775 xvnor.v $xr19, $xr21, $xr2
    \\784d2871 vandn.v $vr24, $vr11, $vr19
    \\d7732875 xvandn.v $xr23, $xr30, $xr28
    \\7dfa2871 vorn.v $vr29, $vr19, $vr30
    \\ddbc2875 xvorn.v $xr29, $xr6, $xr15
    \\bc792b71 vfrstp.b $vr28, $vr13, $vr30
    \\fb342b75 xvfrstp.b $xr27, $xr7, $xr13
    \\4d8b2b71 vfrstp.h $vr13, $vr26, $vr2
    \\c7b12b75 xvfrstp.h $xr7, $xr14, $xr12
    \\c8682d71 vadd.q $vr8, $vr6, $vr26
    \\521b2d75 xvadd.q $xr18, $xr26, $xr6
    \\f0b42d71 vsub.q $vr16, $vr7, $vr13
    \\87be2d75 xvsub.q $xr7, $xr20, $xr15
    \\59c13071 vfadd.s $vr25, $vr10, $vr16
    \\0fd63075 xvfadd.s $xr15, $xr16, $xr21
    \\d6703171 vfadd.d $vr22, $vr6, $vr28
    \\f0483175 xvfadd.d $xr16, $xr7, $xr18
    \\cd8d3271 vfsub.s $vr13, $vr14, $vr3
    \\e2a63275 xvfsub.s $xr2, $xr23, $xr9
    \\ec273371 vfsub.d $vr12, $vr31, $vr9
    \\34443375 xvfsub.d $xr20, $xr1, $xr17
    \\06a73871 vfmul.s $vr6, $vr24, $vr9
    \\b1cd3875 xvfmul.s $xr17, $xr13, $xr19
    \\be5e3971 vfmul.d $vr30, $vr21, $vr23
    \\27113975 xvfmul.d $xr7, $xr9, $xr4
    \\4c943a71 vfdiv.s $vr12, $vr2, $vr5
    \\d8e73a75 xvfdiv.s $xr24, $xr30, $xr25
    \\ac643b71 vfdiv.d $vr12, $vr5, $vr25
    \\086f3b75 xvfdiv.d $xr8, $xr24, $xr27
    \\9e843c71 vfmax.s $vr30, $vr4, $vr1
    \\6bb73c75 xvfmax.s $xr11, $xr27, $xr13
    \\6f703d71 vfmax.d $vr15, $vr3, $vr28
    \\bd2d3d75 xvfmax.d $xr29, $xr13, $xr11
    \\29f73e71 vfmin.s $vr9, $vr25, $vr29
    \\d18a3e75 xvfmin.s $xr17, $xr22, $xr2
    \\aa513f71 vfmin.d $vr10, $vr13, $vr20
    \\080a3f75 xvfmin.d $xr8, $xr16, $xr2
    \\a7c44071 vfmaxa.s $vr7, $vr5, $vr17
    \\b4884075 xvfmaxa.s $xr20, $xr5, $xr2
    \\47394171 vfmaxa.d $vr7, $vr10, $vr14
    \\0e4a4175 xvfmaxa.d $xr14, $xr16, $xr18
    \\b7c44271 vfmina.s $vr23, $vr5, $vr17
    \\57a64275 xvfmina.s $xr23, $xr18, $xr9
    \\0b3f4371 vfmina.d $vr11, $vr24, $vr15
    \\b6154375 xvfmina.d $xr22, $xr13, $xr5
    \\fd6c4671 vfcvt.h.s $vr29, $vr7, $vr27
    \\495e4675 xvfcvt.h.s $xr9, $xr18, $xr23
    \\af954671 vfcvt.s.d $vr15, $vr13, $vr5
    \\2df24675 xvfcvt.s.d $xr13, $xr17, $xr28
    \\0c114871 vffint.s.l $vr12, $vr8, $vr4
    \\8a314875 xvffint.s.l $xr10, $xr12, $xr12
    \\f4944971 vftint.w.d $vr20, $vr7, $vr5
    \\82874975 xvftint.w.d $xr2, $xr28, $xr1
    \\b8424a71 vftintrm.w.d $vr24, $vr21, $vr16
    \\33684a75 xvftintrm.w.d $xr19, $xr1, $xr26
    \\19ab4a71 vftintrp.w.d $vr25, $vr24, $vr10
    \\d68e4a75 xvftintrp.w.d $xr22, $xr22, $xr3
    \\9e1f4b71 vftintrz.w.d $vr30, $vr28, $vr7
    \\f2324b75 xvftintrz.w.d $xr18, $xr23, $xr12
    \\96fc4b71 vftintrne.w.d $vr22, $vr4, $vr31
    \\99b34b75 xvftintrne.w.d $xr25, $xr28, $xr12
    \\48d77a71 vshuf.h $vr8, $vr26, $vr21
    \\69e87a75 xvshuf.h $xr9, $xr3, $xr26
    \\8e347b71 vshuf.w $vr14, $vr4, $vr13
    \\50407b75 xvshuf.w $xr16, $xr2, $xr16
    \\cdaf7b71 vshuf.d $vr13, $vr30, $vr11
    \\0ade7b75 xvshuf.d $xr10, $xr16, $xr23
    \\09191f09 vfmadd.s $vr9, $vr8, $vr6, $vr30
    \\edc01c0a xvfmadd.s $xr13, $xr7, $xr16, $xr25
    \\86d92b09 vfmadd.d $vr6, $vr12, $vr22, $vr23
    \\280e2c0a xvfmadd.d $xr8, $xr17, $xr3, $xr24
    \\cb3b5d09 vfmsub.s $vr11, $vr30, $vr14, $vr26
    \\05ce540a xvfmsub.s $xr5, $xr16, $xr19, $xr9
    \\974b6509 vfmsub.d $vr23, $vr28, $vr18, $vr10
    \\d7876e0a xvfmsub.d $xr23, $xr30, $xr1, $xr29
    \\8d309f09 vfnmadd.s $vr13, $vr4, $vr12, $vr30
    \\c3b7940a xvfnmadd.s $xr3, $xr30, $xr13, $xr9
    \\a241ae09 vfnmadd.d $vr2, $vr13, $vr16, $vr28
    \\5341ac0a xvfnmadd.d $xr19, $xr10, $xr16, $xr24
    \\aba7d109 vfnmsub.s $vr11, $vr29, $vr9, $vr3
    \\41b0d50a xvfnmsub.s $xr1, $xr2, $xr12, $xr11
    \\9d4de509 vfnmsub.d $vr29, $vr12, $vr19, $vr10
    \\69dbee0a xvfnmsub.d $xr9, $xr27, $xr22, $xr29
    \\a642500c vfcmp.caf.s $vr6, $vr21, $vr16
    \\8d2e900c xvfcmp.caf.s $xr13, $xr20, $xr11
    \\bf33600c vfcmp.caf.d $vr31, $vr29, $vr12
    \\615ea00c xvfcmp.caf.d $xr1, $xr19, $xr23
    \\ffe4500c vfcmp.saf.s $vr31, $vr7, $vr25
    \\a38a900c xvfcmp.saf.s $xr3, $xr21, $xr2
    \\54ba600c vfcmp.saf.d $vr20, $vr18, $vr14
    \\d48da00c xvfcmp.saf.d $xr20, $xr14, $xr3
    \\696c510c vfcmp.clt.s $vr9, $vr3, $vr27
    \\af3f910c xvfcmp.clt.s $xr15, $xr29, $xr15
    \\ed7b610c vfcmp.clt.d $vr13, $vr31, $vr30
    \\4d68a10c xvfcmp.clt.d $xr13, $xr2, $xr26
    \\c5c6510c vfcmp.slt.s $vr5, $vr22, $vr17
    \\49c1910c xvfcmp.slt.s $xr9, $xr10, $xr16
    \\0c86610c vfcmp.slt.d $vr12, $vr16, $vr1
    \\859ea10c xvfcmp.slt.d $xr5, $xr20, $xr7
    \\0925520c vfcmp.ceq.s $vr9, $vr8, $vr9
    \\1621920c xvfcmp.ceq.s $xr22, $xr8, $xr8
    \\3178620c vfcmp.ceq.d $vr17, $vr1, $vr30
    \\b205a20c xvfcmp.ceq.d $xr18, $xr13, $xr1
    \\48c2520c vfcmp.seq.s $vr8, $vr18, $vr16
    \\bce6920c xvfcmp.seq.s $xr28, $xr21, $xr25
    \\72d0620c vfcmp.seq.d $vr18, $vr3, $vr20
    \\5bf6a20c xvfcmp.seq.d $xr27, $xr18, $xr29
    \\fb6a530c vfcmp.cle.s $vr27, $vr23, $vr26
    \\2b31930c xvfcmp.cle.s $xr11, $xr9, $xr12
    \\a407630c vfcmp.cle.d $vr4, $vr29, $vr1
    \\4b5fa30c xvfcmp.cle.d $xr11, $xr26, $xr23
    \\e7b6530c vfcmp.sle.s $vr7, $vr23, $vr13
    \\d6fc930c xvfcmp.sle.s $xr22, $xr6, $xr31
    \\679b630c vfcmp.sle.d $vr7, $vr27, $vr6
    \\66d1a30c xvfcmp.sle.d $xr6, $xr11, $xr20
    \\176a540c vfcmp.cun.s $vr23, $vr16, $vr26
    \\5331940c xvfcmp.cun.s $xr19, $xr10, $xr12
    \\4e31640c vfcmp.cun.d $vr14, $vr10, $vr12
    \\d84aa40c xvfcmp.cun.d $xr24, $xr22, $xr18
    \\10d5540c vfcmp.sun.s $vr16, $vr8, $vr21
    \\88ad940c xvfcmp.sun.s $xr8, $xr12, $xr11
    \\d7f8640c vfcmp.sun.d $vr23, $vr6, $vr30
    \\1197a40c xvfcmp.sun.d $xr17, $xr24, $xr5
    \\7d0c550c vfcmp.cult.s $vr29, $vr3, $vr3
    \\9b74950c xvfcmp.cult.s $xr27, $xr4, $xr29
    \\5711650c vfcmp.cult.d $vr23, $vr10, $vr4
    \\fc45a50c xvfcmp.cult.d $xr28, $xr15, $xr17
    \\d9c2550c vfcmp.sult.s $vr25, $vr22, $vr16
    \\c2d0950c xvfcmp.sult.s $xr2, $xr6, $xr20
    \\dcf1650c vfcmp.sult.d $vr28, $vr14, $vr28
    \\50b0a50c xvfcmp.sult.d $xr16, $xr2, $xr12
    \\a945560c vfcmp.cueq.s $vr9, $vr13, $vr17
    \\585f960c xvfcmp.cueq.s $xr24, $xr26, $xr23
    \\2d5d660c vfcmp.cueq.d $vr13, $vr9, $vr23
    \\3531a60c xvfcmp.cueq.d $xr21, $xr9, $xr12
    \\d7ae560c vfcmp.sueq.s $vr23, $vr22, $vr11
    \\66f1960c xvfcmp.sueq.s $xr6, $xr11, $xr28
    \\f9ec660c vfcmp.sueq.d $vr25, $vr7, $vr27
    \\7397a60c xvfcmp.sueq.d $xr19, $xr27, $xr5
    \\d355570c vfcmp.cule.s $vr19, $vr14, $vr21
    \\b750970c xvfcmp.cule.s $xr23, $xr5, $xr20
    \\7827670c vfcmp.cule.d $vr24, $vr27, $vr9
    \\da14a70c xvfcmp.cule.d $xr26, $xr6, $xr5
    \\a7d1570c vfcmp.sule.s $vr7, $vr13, $vr20
    \\56a1970c xvfcmp.sule.s $xr22, $xr10, $xr8
    \\d584670c vfcmp.sule.d $vr21, $vr6, $vr1
    \\70dea70c xvfcmp.sule.d $xr16, $xr19, $xr23
    \\5f7b580c vfcmp.cne.s $vr31, $vr26, $vr30
    \\255d980c xvfcmp.cne.s $xr5, $xr9, $xr23
    \\c925680c vfcmp.cne.d $vr9, $vr14, $vr9
    \\d536a80c xvfcmp.cne.d $xr21, $xr22, $xr13
    \\cddb580c vfcmp.sne.s $vr13, $vr30, $vr22
    \\4598980c xvfcmp.sne.s $xr5, $xr2, $xr6
    \\97f0680c vfcmp.sne.d $vr23, $vr4, $vr28
    \\e2a8a80c xvfcmp.sne.d $xr2, $xr7, $xr10
    \\0c4b5a0c vfcmp.cor.s $vr12, $vr24, $vr18
    \\9a349a0c xvfcmp.cor.s $xr26, $xr4, $xr13
    \\ab076a0c vfcmp.cor.d $vr11, $vr29, $vr1
    \\5b72aa0c xvfcmp.cor.d $xr27, $xr18, $xr28
    \\d0b05a0c vfcmp.sor.s $vr16, $vr6, $vr12
    \\43bd9a0c xvfcmp.sor.s $xr3, $xr10, $xr15
    \\9aef6a0c vfcmp.sor.d $vr26, $vr28, $vr27
    \\55a1aa0c xvfcmp.sor.d $xr21, $xr10, $xr8
    \\0d535c0c vfcmp.cune.s $vr13, $vr24, $vr20
    \\2e179c0c xvfcmp.cune.s $xr14, $xr25, $xr5
    \\b3596c0c vfcmp.cune.d $vr19, $vr13, $vr22
    \\f748ac0c xvfcmp.cune.d $xr23, $xr7, $xr18
    \\4af35c0c vfcmp.sune.s $vr10, $vr26, $vr28
    \\e5999c0c xvfcmp.sune.s $xr5, $xr15, $xr6
    \\9bc86c0c vfcmp.sune.d $vr27, $vr4, $vr18
    \\bea7ac0c xvfcmp.sune.d $xr30, $xr29, $xr9
    \\1d3a120d vbitsel.v $vr29, $vr16, $vr14, $vr4
    \\65f5200d xvbitsel.v $xr5, $xr11, $xr29, $xr1
    \\69ce520d vshuf.b $vr9, $vr19, $vr19, $vr5
    \\a9b6640d xvshuf.b $xr9, $xr21, $xr13, $xr9
    \\0b558072 vseqi.b $vr11, $vr8, -11
    \\f01c8076 xvseqi.b $xr16, $xr7, 7
    \\32cd8072 vseqi.h $vr18, $vr9, -13
    \\65c08076 xvseqi.h $xr5, $xr3, -16
    \\3d0f8172 vseqi.w $vr29, $vr25, 3
    \\76408176 xvseqi.w $xr22, $xr3, -16
    \\66b98172 vseqi.d $vr6, $vr11, 14
    \\45f38176 xvseqi.d $xr5, $xr26, -4
    \\dc398272 vslei.b $vr28, $vr14, 14
    \\c2198276 xvslei.b $xr2, $xr14, 6
    \\5aa68272 vslei.h $vr26, $vr18, 9
    \\52f48276 xvslei.h $xr18, $xr2, -3
    \\92028372 vslei.w $vr18, $vr20, 0
    \\e9088376 xvslei.w $xr9, $xr7, 2
    \\1cb18372 vslei.d $vr28, $vr8, 12
    \\73cf8376 xvslei.d $xr19, $xr27, -13
    \\86078472 vslei.bu $vr6, $vr28, 1
    \\df1c8476 xvslei.bu $xr31, $xr6, 7
    \\76c48472 vslei.hu $vr22, $vr3, 17
    \\2ccc8476 xvslei.hu $xr12, $xr1, 19
    \\23768572 vslei.wu $vr3, $vr17, 29
    \\a1378576 xvslei.wu $xr1, $xr29, 13
    \\e3df8572 vslei.du $vr3, $vr31, 23
    \\21c38576 xvslei.du $xr1, $xr25, 16
    \\1a3d8672 vslti.b $vr26, $vr8, 15
    \\4d598676 xvslti.b $xr13, $xr10, -10
    \\febb8672 vslti.h $vr30, $vr31, 14
    \\6dab8676 xvslti.h $xr13, $xr27, 10
    \\a9478772 vslti.w $vr9, $vr29, -15
    \\61668776 xvslti.w $xr1, $xr19, -7
    \\68a18772 vslti.d $vr8, $vr11, 8
    \\98858776 xvslti.d $xr24, $xr12, 1
    \\9a718872 vslti.bu $vr26, $vr12, 28
    \\4c458876 xvslti.bu $xr12, $xr10, 17
    \\a3d38872 vslti.hu $vr3, $vr29, 20
    \\94c08876 xvslti.hu $xr20, $xr4, 16
    \\eb2c8972 vslti.wu $vr11, $vr7, 11
    \\47208976 xvslti.wu $xr7, $xr2, 8
    \\52b58972 vslti.du $vr18, $vr10, 13
    \\86998976 xvslti.du $xr6, $xr12, 6
    \\a55c8a72 vaddi.bu $vr5, $vr5, 23
    \\cc6c8a76 xvaddi.bu $xr12, $xr6, 27
    \\21e48a72 vaddi.hu $vr1, $vr1, 25
    \\51e48a76 xvaddi.hu $xr17, $xr2, 25
    \\64358b72 vaddi.wu $vr4, $vr11, 13
    \\a12f8b76 xvaddi.wu $xr1, $xr29, 11
    \\6b988b72 vaddi.du $vr11, $vr3, 6
    \\73ed8b76 xvaddi.du $xr19, $xr11, 27
    \\f03b8c72 vsubi.bu $vr16, $vr31, 14
    \\d02d8c76 xvsubi.bu $xr16, $xr14, 11
    \\3b918c72 vsubi.hu $vr27, $vr9, 4
    \\b6d18c76 xvsubi.hu $xr22, $xr13, 20
    \\dd588d72 vsubi.wu $vr29, $vr6, 22
    \\31248d76 xvsubi.wu $xr17, $xr1, 9
    \\b8e28d72 vsubi.du $vr24, $vr21, 24
    \\be8e8d76 xvsubi.du $xr30, $xr21, 3
    \\871a9072 vmaxi.b $vr7, $vr20, 6
    \\fd2d9076 xvmaxi.b $xr29, $xr15, 11
    \\71de9072 vmaxi.h $vr17, $vr19, -9
    \\64b79076 xvmaxi.h $xr4, $xr27, 13
    \\ce369172 vmaxi.w $vr14, $vr22, 13
    \\6e239176 xvmaxi.w $xr14, $xr27, 8
    \\11a19172 vmaxi.d $vr17, $vr8, 8
    \\54ca9176 xvmaxi.d $xr20, $xr18, -14
    \\d14b9272 vmini.b $vr17, $vr30, -14
    \\b1329276 xvmini.b $xr17, $xr21, 12
    \\4fc99272 vmini.h $vr15, $vr10, -14
    \\54909276 xvmini.h $xr20, $xr2, 4
    \\45369372 vmini.w $vr5, $vr18, 13
    \\2b119376 xvmini.w $xr11, $xr9, 4
    \\07bb9372 vmini.d $vr7, $vr24, 14
    \\b2cd9376 xvmini.d $xr18, $xr13, -13
    \\fc239472 vmaxi.bu $vr28, $vr31, 8
    \\b97f9476 xvmaxi.bu $xr25, $xr29, 31
    \\04ad9472 vmaxi.hu $vr4, $vr8, 11
    \\dba79476 xvmaxi.hu $xr27, $xr30, 9
    \\9b189572 vmaxi.wu $vr27, $vr4, 6
    \\31419576 xvmaxi.wu $xr17, $xr9, 16
    \\c3889572 vmaxi.du $vr3, $vr6, 2
    \\77c19576 xvmaxi.du $xr23, $xr11, 16
    \\515b9672 vmini.bu $vr17, $vr26, 22
    \\ef009676 xvmini.bu $xr15, $xr7, 0
    \\dcb19672 vmini.hu $vr28, $vr14, 12
    \\30bd9676 xvmini.hu $xr16, $xr9, 15
    \\83709772 vmini.wu $vr3, $vr4, 28
    \\3a7f9776 xvmini.wu $xr26, $xr25, 31
    \\1d919772 vmini.du $vr29, $vr8, 4
    \\1a8e9776 xvmini.du $xr26, $xr16, 3
    \\99138e72 vbsll.v $vr25, $vr28, 4
    \\fa278e76 xvbsll.v $xr26, $xr31, 9
    \\9aad8e72 vbsrl.v $vr26, $vr12, 11
    \\64898e76 xvbsrl.v $xr4, $xr11, 2
    \\9e399a72 vfrstpi.b $vr30, $vr12, 14
    \\5b1d9a76 xvfrstpi.b $xr27, $xr10, 7
    \\cee09a72 vfrstpi.h $vr14, $vr6, 24
    \\81f79a76 xvfrstpi.h $xr1, $xr28, 29
    \\1d26a072 vrotri.b $vr29, $vr16, 1
    \\a32ea076 xvrotri.b $xr3, $xr21, 3
    \\b26aa072 vrotri.h $vr18, $vr21, 10
    \\fd5ba076 xvrotri.h $xr29, $xr31, 6
    \\d2eea072 vrotri.w $vr18, $vr22, 27
    \\2dd4a076 xvrotri.w $xr13, $xr1, 21
    \\778da172 vrotri.d $vr23, $vr11, 35
    \\966aa176 xvrotri.d $xr22, $xr20, 26
    \\f728a472 vsrlri.b $vr23, $vr7, 2
    \\b928a476 xvsrlri.b $xr25, $xr5, 2
    \\777aa472 vsrlri.h $vr23, $vr19, 14
    \\a260a476 xvsrlri.h $xr2, $xr5, 8
    \\24d9a472 vsrlri.w $vr4, $vr9, 22
    \\94daa476 xvsrlri.w $xr20, $xr20, 22
    \\ea04a572 vsrlri.d $vr10, $vr7, 1
    \\e36aa576 xvsrlri.d $xr3, $xr23, 26
    \\f836a872 vsrari.b $vr24, $vr23, 5
    \\5c39a876 xvsrari.b $xr28, $xr10, 6
    \\a748a872 vsrari.h $vr7, $vr5, 2
    \\3575a876 xvsrari.h $xr21, $xr9, 13
    \\6ceba872 vsrari.w $vr12, $vr27, 26
    \\e9a1a876 xvsrari.w $xr9, $xr15, 8
    \\9130a972 vsrari.d $vr17, $vr4, 12
    \\2cd6a976 xvsrari.d $xr12, $xr17, 53
    \\08261073 vbitclri.b $vr8, $vr16, 1
    \\8a301077 xvbitclri.b $xr10, $xr4, 4
    \\9f4b1073 vbitclri.h $vr31, $vr28, 2
    \\b67a1077 xvbitclri.h $xr22, $xr21, 14
    \\c8fb1073 vbitclri.w $vr8, $vr30, 30
    \\ede81077 xvbitclri.w $xr13, $xr7, 26
    \\14e51173 vbitclri.d $vr20, $vr8, 57
    \\75b81177 xvbitclri.d $xr21, $xr3, 46
    \\6e311473 vbitseti.b $vr14, $vr11, 4
    \\f3311477 xvbitseti.b $xr19, $xr15, 4
    \\ca421473 vbitseti.h $vr10, $vr22, 0
    \\965e1477 xvbitseti.h $xr22, $xr20, 7
    \\c1dd1473 vbitseti.w $vr1, $vr14, 23
    \\65c21477 xvbitseti.w $xr5, $xr19, 16
    \\cd8d1573 vbitseti.d $vr13, $vr14, 35
    \\8b341577 xvbitseti.d $xr11, $xr4, 13
    \\d2261873 vbitrevi.b $vr18, $vr22, 1
    \\af2f1877 xvbitrevi.b $xr15, $xr29, 3
    \\436f1873 vbitrevi.h $vr3, $vr26, 11
    \\81411877 xvbitrevi.h $xr1, $xr12, 0
    \\78da1873 vbitrevi.w $vr24, $vr19, 22
    \\7d871877 xvbitrevi.w $xr29, $xr27, 1
    \\b64e1973 vbitrevi.d $vr22, $vr21, 19
    \\70b81977 xvbitrevi.d $xr16, $xr3, 46
    \\e6352473 vsat.b $vr6, $vr15, 5
    \\d0222477 xvsat.b $xr16, $xr22, 0
    \\28702473 vsat.h $vr8, $vr1, 12
    \\6e5f2477 xvsat.h $xr14, $xr27, 7
    \\559e2473 vsat.w $vr21, $vr18, 7
    \\62f42477 xvsat.w $xr2, $xr3, 29
    \\b56d2573 vsat.d $vr21, $vr13, 27
    \\716a2577 xvsat.d $xr17, $xr19, 26
    \\90292873 vsat.bu $vr16, $vr12, 2
    \\b1252877 xvsat.bu $xr17, $xr13, 1
    \\584b2873 vsat.hu $vr24, $vr26, 2
    \\c1602877 xvsat.hu $xr1, $xr6, 8
    \\56fb2873 vsat.wu $vr22, $vr26, 30
    \\b99f2877 xvsat.wu $xr25, $xr29, 7
    \\ee4d2973 vsat.du $vr14, $vr15, 19
    \\81b92977 xvsat.du $xr1, $xr12, 46
    \\7f232c73 vslli.b $vr31, $vr27, 0
    \\84392c77 xvslli.b $xr4, $xr12, 6
    \\524e2c73 vslli.h $vr18, $vr18, 3
    \\594f2c77 xvslli.h $xr25, $xr26, 3
    \\2a9e2c73 vslli.w $vr10, $vr17, 7
    \\63be2c77 xvslli.w $xr3, $xr19, 15
    \\c52e2d73 vslli.d $vr5, $vr22, 11
    \\319e2d77 xvslli.d $xr17, $xr17, 39
    \\8a2d3073 vsrli.b $vr10, $vr12, 3
    \\683a3077 xvsrli.b $xr8, $xr19, 6
    \\4f583073 vsrli.h $vr15, $vr2, 6
    \\f3553077 xvsrli.h $xr19, $xr15, 5
    \\92f43073 vsrli.w $vr18, $vr4, 29
    \\859b3077 xvsrli.w $xr5, $xr28, 6
    \\9a4f3173 vsrli.d $vr26, $vr28, 19
    \\655a3177 xvsrli.d $xr5, $xr19, 22
    \\8e263473 vsrai.b $vr14, $vr20, 1
    \\6e233477 xvsrai.b $xr14, $xr27, 0
    \\a84c3473 vsrai.h $vr8, $vr5, 3
    \\18733477 xvsrai.h $xr24, $xr24, 12
    \\46853473 vsrai.w $vr6, $vr10, 1
    \\8dfc3477 xvsrai.w $xr13, $xr4, 31
    \\ca173573 vsrai.d $vr10, $vr30, 5
    \\cd993577 xvsrai.d $xr13, $xr14, 38
    \\e3300873 vsllwil.h.b $vr3, $vr7, 4
    \\92380877 xvsllwil.h.b $xr18, $xr4, 6
    \\ab3f0c73 vsllwil.hu.bu $vr11, $vr29, 7
    \\a72a0c77 xvsllwil.hu.bu $xr7, $xr21, 2
    \\334e0873 vsllwil.w.h $vr19, $vr17, 3
    \\ad660877 xvsllwil.w.h $xr13, $xr21, 9
    \\09630c73 vsllwil.wu.hu $vr9, $vr24, 8
    \\88490c77 xvsllwil.wu.hu $xr8, $xr12, 2
    \\4efb0873 vsllwil.d.w $vr14, $vr26, 30
    \\8ded0877 xvsllwil.d.w $xr13, $xr12, 27
    \\eb9d0c73 vsllwil.du.wu $vr11, $vr15, 7
    \\428d0c77 xvsllwil.du.wu $xr2, $xr10, 3
    \\26020973 vextl.q.d $vr6, $vr17
    \\4d020977 xvextl.q.d $xr13, $xr18
    \\ab010d73 vextl.qu.du $vr11, $vr13
    \\1b010d77 xvextl.qu.du $xr27, $xr8
    \\96f88273 vextrins.d $vr22, $vr4, 190
    \\62e18277 xvextrins.d $xr2, $xr11, 184
    \\f0d78573 vextrins.w $vr16, $vr31, 117
    \\11e78777 xvextrins.w $xr17, $xr24, 249
    \\38fc8a73 vextrins.h $vr24, $vr1, 191
    \\6ed68877 xvextrins.h $xr14, $xr19, 53
    \\e1da8e73 vextrins.b $vr1, $vr23, 182
    \\1fed8e77 xvextrins.b $xr31, $xr8, 187
    \\9ff29273 vshuf4i.b $vr31, $vr20, 188
    \\5bad9177 xvshuf4i.b $xr27, $xr10, 107
    \\34739473 vshuf4i.h $vr20, $vr25, 28
    \\cbf89777 xvshuf4i.h $xr11, $xr6, 254
    \\24c29a73 vshuf4i.w $vr4, $vr17, 176
    \\82bf9877 xvshuf4i.w $xr2, $xr28, 47
    \\27299e73 vshuf4i.d $vr7, $vr9, 138
    \\5a679f77 xvshuf4i.d $xr26, $xr26, 217
    \\95ffc673 vbitseli.b $vr21, $vr28, 191
    \\6d48c677 xvbitseli.b $xr13, $xr3, 146
    \\d3c6d073 vandi.b $vr19, $vr22, 49
    \\a3cdd177 xvandi.b $xr3, $xr13, 115
    \\3ba1d673 vori.b $vr27, $vr9, 168
    \\6231d577 xvori.b $xr2, $xr11, 76
    \\bb48da73 vxori.b $vr27, $vr5, 146
    \\5575d877 xvxori.b $xr21, $xr10, 29
    \\1962dc73 vnori.b $vr25, $vr16, 24
    \\8daadc77 xvnori.b $xr13, $xr20, 42
    \\b21be373 vldi $vr18, -1827
    \\7eb8e077 xvldi $xr30, 1475
    \\f52ee473 vpermi.w $vr21, $vr23, 11
    \\d4b3e577 xvpermi.w $xr20, $xr30, 108
    \\7341e073 vrepli.b $vr19, -501
    \\bb3ae077 xvrepli.b $xr27, 469
    \\ee95e073 vrepli.h $vr14, 175
    \\36d3e077 xvrepli.h $xr22, -359
    \\4655e173 vrepli.w $vr6, -342
    \\cf63e177 xvrepli.w $xr15, -226
    \\8db2e173 vrepli.d $vr13, 404
    \\d6afe177 xvrepli.d $xr22, 382
    \\9a009c72 vclo.b $vr26, $vr4
    \\6f019c76 xvclo.b $xr15, $xr11
    \\1d079c72 vclo.h $vr29, $vr24
    \\78049c76 xvclo.h $xr24, $xr3
    \\9b089c72 vclo.w $vr27, $vr4
    \\7f0b9c76 xvclo.w $xr31, $xr27
    \\cc0e9c72 vclo.d $vr12, $vr22
    \\5b0e9c76 xvclo.d $xr27, $xr18
    \\97109c72 vclz.b $vr23, $vr4
    \\97109c76 xvclz.b $xr23, $xr4
    \\4d159c72 vclz.h $vr13, $vr10
    \\f7179c76 xvclz.h $xr23, $xr31
    \\551a9c72 vclz.w $vr21, $vr18
    \\c41b9c76 xvclz.w $xr4, $xr30
    \\fc1c9c72 vclz.d $vr28, $vr7
    \\c41d9c76 xvclz.d $xr4, $xr14
    \\4b229c72 vpcnt.b $vr11, $vr18
    \\65239c76 xvpcnt.b $xr5, $xr27
    \\9f249c72 vpcnt.h $vr31, $vr4
    \\85279c76 xvpcnt.h $xr5, $xr28
    \\092a9c72 vpcnt.w $vr9, $vr16
    \\4e289c76 xvpcnt.w $xr14, $xr2
    \\dd2d9c72 vpcnt.d $vr29, $vr14
    \\be2d9c76 xvpcnt.d $xr30, $xr13
    \\c7329c72 vneg.b $vr7, $vr22
    \\d7339c76 xvneg.b $xr23, $xr30
    \\10369c72 vneg.h $vr16, $vr16
    \\ee369c76 xvneg.h $xr14, $xr23
    \\ba399c72 vneg.w $vr26, $vr13
    \\313b9c76 xvneg.w $xr17, $xr25
    \\903c9c72 vneg.d $vr16, $vr4
    \\123f9c76 xvneg.d $xr18, $xr24
    \\dc409c72 vmskltz.b $vr28, $vr6
    \\79429c76 xvmskltz.b $xr25, $xr19
    \\eb449c72 vmskltz.h $vr11, $vr7
    \\81459c76 xvmskltz.h $xr1, $xr12
    \\db489c72 vmskltz.w $vr27, $vr6
    \\95499c76 xvmskltz.w $xr21, $xr12
    \\6d4e9c72 vmskltz.d $vr13, $vr19
    \\3a4e9c76 xvmskltz.d $xr26, $xr17
    \\b6519c72 vmskgez.b $vr22, $vr13
    \\6f529c76 xvmskgez.b $xr15, $xr19
    \\73639c72 vmsknz.b $vr19, $vr27
    \\8f619c76 xvmsknz.b $xr15, $xr12
    \\029a9c72 vseteqz.v $fcc2, $vr16
    \\66999c76 xvseteqz.v $fcc6, $xr11
    \\e19e9c72 vsetnez.v $fcc1, $vr23
    \\079d9c76 xvsetnez.v $fcc7, $xr8
    \\84a19c72 vsetanyeqz.b $fcc4, $vr12
    \\66a29c76 xvsetanyeqz.b $fcc6, $xr19
    \\20b19c72 vsetallnez.b $fcc0, $vr9
    \\41b39c76 xvsetallnez.b $fcc1, $xr26
    \\a4a59c72 vsetanyeqz.h $fcc4, $vr13
    \\e3a69c76 xvsetanyeqz.h $fcc3, $xr23
    \\c3b59c72 vsetallnez.h $fcc3, $vr14
    \\41b69c76 xvsetallnez.h $fcc1, $xr18
    \\c2a99c72 vsetanyeqz.w $fcc2, $vr14
    \\a7a99c76 xvsetanyeqz.w $fcc7, $xr13
    \\87b89c72 vsetallnez.w $fcc7, $vr4
    \\c3b89c76 xvsetallnez.w $fcc3, $xr6
    \\c1ae9c72 vsetanyeqz.d $fcc1, $vr22
    \\24ae9c76 xvsetanyeqz.d $fcc4, $xr17
    \\42bc9c72 vsetallnez.d $fcc2, $vr2
    \\65be9c76 xvsetallnez.d $fcc5, $xr19
    \\46c69c72 vflogb.s $vr6, $vr18
    \\70c59c76 xvflogb.s $xr16, $xr11
    \\b0c89c72 vflogb.d $vr16, $vr5
    \\efcb9c76 xvflogb.d $xr15, $xr31
    \\99d59c72 vfclass.s $vr25, $vr12
    \\5ad59c76 xvfclass.s $xr26, $xr10
    \\04d99c72 vfclass.d $vr4, $vr8
    \\bad89c76 xvfclass.d $xr26, $xr5
    \\e7e49c72 vfsqrt.s $vr7, $vr7
    \\5ce69c76 xvfsqrt.s $xr28, $xr18
    \\98ea9c72 vfsqrt.d $vr24, $vr20
    \\8ce89c76 xvfsqrt.d $xr12, $xr4
    \\26f79c72 vfrecip.s $vr6, $vr25
    \\67f69c76 xvfrecip.s $xr7, $xr19
    \\a6fb9c72 vfrecip.d $vr6, $vr29
    \\9ef99c76 xvfrecip.d $xr30, $xr12
    \\77059d72 vfrsqrt.s $vr23, $vr11
    \\8c049d76 xvfrsqrt.s $xr12, $xr4
    \\5f0b9d72 vfrsqrt.d $vr31, $vr26
    \\570b9d76 xvfrsqrt.d $xr23, $xr26
    \\8a169d72 vfrecipe.s $vr10, $vr20
    \\7c179d76 xvfrecipe.s $xr28, $xr27
    \\38199d72 vfrecipe.d $vr24, $vr9
    \\04199d76 xvfrecipe.d $xr4, $xr8
    \\2c249d72 vfrsqrte.s $vr12, $vr1
    \\46269d76 xvfrsqrte.s $xr6, $xr18
    \\3d299d72 vfrsqrte.d $vr29, $vr9
    \\56299d76 xvfrsqrte.d $xr22, $xr10
    \\2a359d72 vfrint.s $vr10, $vr9
    \\b2349d76 xvfrint.s $xr18, $xr5
    \\093a9d72 vfrint.d $vr9, $vr16
    \\23399d76 xvfrint.d $xr3, $xr9
    \\41459d72 vfrintrm.s $vr1, $vr10
    \\3a459d76 xvfrintrm.s $xr26, $xr9
    \\3f4a9d72 vfrintrm.d $vr31, $vr17
    \\854b9d76 xvfrintrm.d $xr5, $xr28
    \\cd549d72 vfrintrp.s $vr13, $vr6
    \\9b579d76 xvfrintrp.s $xr27, $xr28
    \\925b9d72 vfrintrp.d $vr18, $vr28
    \\855a9d76 xvfrintrp.d $xr5, $xr20
    \\43669d72 vfrintrz.s $vr3, $vr18
    \\1a679d76 xvfrintrz.s $xr26, $xr24
    \\466a9d72 vfrintrz.d $vr6, $vr18
    \\d96a9d76 xvfrintrz.d $xr25, $xr22
    \\d7779d72 vfrintrne.s $vr23, $vr30
    \\33779d76 xvfrintrne.s $xr19, $xr25
    \\35799d72 vfrintrne.d $vr21, $vr9
    \\4a789d76 xvfrintrne.d $xr10, $xr2
    \\ceeb9d72 vfcvtl.s.h $vr14, $vr30
    \\99e99d76 xvfcvtl.s.h $xr25, $xr12
    \\55ef9d72 vfcvth.s.h $vr21, $vr26
    \\12ed9d76 xvfcvth.s.h $xr18, $xr8
    \\f0f19d72 vfcvtl.d.s $vr16, $vr15
    \\96f19d76 xvfcvtl.d.s $xr22, $xr12
    \\0cf79d72 vfcvth.d.s $vr12, $vr24
    \\e7f79d76 xvfcvth.d.s $xr7, $xr31
    \\35029e72 vffint.s.w $vr21, $vr17
    \\69029e76 xvffint.s.w $xr9, $xr19
    \\98059e72 vffint.s.wu $vr24, $vr12
    \\1d059e76 xvffint.s.wu $xr29, $xr8
    \\e30b9e72 vffint.d.l $vr3, $vr31
    \\92089e76 xvffint.d.l $xr18, $xr4
    \\f30f9e72 vffint.d.lu $vr19, $vr31
    \\de0e9e76 xvffint.d.lu $xr30, $xr22
    \\78109e72 vffintl.d.w $vr24, $vr3
    \\aa139e76 xvffintl.d.w $xr10, $xr29
    \\81149e72 vffinth.d.w $vr1, $vr4
    \\7e169e76 xvffinth.d.w $xr30, $xr19
    \\9f309e72 vftint.w.s $vr31, $vr4
    \\87319e76 xvftint.w.s $xr7, $xr12
    \\8a359e72 vftint.l.d $vr10, $vr12
    \\bc349e76 xvftint.l.d $xr28, $xr5
    \\e23b9e72 vftintrm.w.s $vr2, $vr31
    \\d63a9e76 xvftintrm.w.s $xr22, $xr22
    \\a33c9e72 vftintrm.l.d $vr3, $vr5
    \\c13d9e76 xvftintrm.l.d $xr1, $xr14
    \\b3409e72 vftintrp.w.s $vr19, $vr5
    \\dd429e76 xvftintrp.w.s $xr29, $xr22
    \\5c479e72 vftintrp.l.d $vr28, $vr26
    \\3e469e76 xvftintrp.l.d $xr30, $xr17
    \\72489e72 vftintrz.w.s $vr18, $vr3
    \\2e4a9e76 xvftintrz.w.s $xr14, $xr17
    \\d64c9e72 vftintrz.l.d $vr22, $vr6
    \\234e9e76 xvftintrz.l.d $xr3, $xr17
    \\97519e72 vftintrne.w.s $vr23, $vr12
    \\14529e76 xvftintrne.w.s $xr20, $xr16
    \\fe549e72 vftintrne.l.d $vr30, $vr7
    \\fd569e76 xvftintrne.l.d $xr29, $xr23
    \\c4599e72 vftint.wu.s $vr4, $vr14
    \\055a9e76 xvftint.wu.s $xr5, $xr16
    \\675c9e72 vftint.lu.d $vr7, $vr3
    \\175e9e76 xvftint.lu.d $xr23, $xr16
    \\41729e72 vftintrz.wu.s $vr1, $vr18
    \\bf739e76 xvftintrz.wu.s $xr31, $xr29
    \\72749e72 vftintrz.lu.d $vr18, $vr3
    \\a5779e76 xvftintrz.lu.d $xr5, $xr29
    \\2a819e72 vftintl.l.s $vr10, $vr9
    \\0b819e76 xvftintl.l.s $xr11, $xr8
    \\37859e72 vftinth.l.s $vr23, $vr9
    \\bf849e76 xvftinth.l.s $xr31, $xr5
    \\f28b9e72 vftintrml.l.s $vr18, $vr31
    \\dc8b9e76 xvftintrml.l.s $xr28, $xr30
    \\858f9e72 vftintrmh.l.s $vr5, $vr28
    \\ce8f9e76 xvftintrmh.l.s $xr14, $xr30
    \\3a909e72 vftintrpl.l.s $vr26, $vr1
    \\14929e76 xvftintrpl.l.s $xr20, $xr16
    \\7a969e72 vftintrph.l.s $vr26, $vr19
    \\76969e76 xvftintrph.l.s $xr22, $xr19
    \\b49b9e72 vftintrzl.l.s $vr20, $vr29
    \\74999e76 xvftintrzl.l.s $xr20, $xr11
    \\de9c9e72 vftintrzh.l.s $vr30, $vr6
    \\239f9e76 xvftintrzh.l.s $xr3, $xr25
    \\d1a09e72 vftintrnel.l.s $vr17, $vr6
    \\dfa39e76 xvftintrnel.l.s $xr31, $xr30
    \\82a49e72 vftintrneh.l.s $vr2, $vr4
    \\44a59e76 xvftintrneh.l.s $xr4, $xr10
    \\5ce19e72 vexth.h.b $vr28, $vr10
    \\3fe09e76 xvexth.h.b $xr31, $xr1
    \\4ee49e72 vexth.w.h $vr14, $vr2
    \\65e79e76 xvexth.w.h $xr5, $xr27
    \\e6ea9e72 vexth.d.w $vr6, $vr23
    \\34ea9e76 xvexth.d.w $xr20, $xr17
    \\7cee9e72 vexth.q.d $vr28, $vr19
    \\39ef9e76 xvexth.q.d $xr25, $xr25
    \\56f39e72 vexth.hu.bu $vr22, $vr26
    \\23f09e76 xvexth.hu.bu $xr3, $xr1
    \\6cf49e72 vexth.wu.hu $vr12, $vr3
    \\5ff79e76 xvexth.wu.hu $xr31, $xr26
    \\a7f99e72 vexth.du.wu $vr7, $vr13
    \\1bf99e76 xvexth.du.wu $xr27, $xr8
    \\8efd9e72 vexth.qu.du $vr14, $vr12
    \\0bfd9e76 xvexth.qu.du $xr11, $xr8
    \\ac019f72 vreplgr2vr.b $vr12, $r13
    \\a1039f76 xvreplgr2vr.b $xr1, $r29
    \\19059f72 vreplgr2vr.h $vr25, $r8
    \\49049f76 xvreplgr2vr.h $xr9, $r2
    \\93099f72 vreplgr2vr.w $vr19, $r12
    \\110b9f76 xvreplgr2vr.w $xr17, $r24
    \\2b0e9f72 vreplgr2vr.d $vr11, $r17
    \\960d9f76 xvreplgr2vr.d $xr22, $r12
    \\af9eeb72 vinsgr2vr.b $vr15, $r21, 7
    \\beb7ef72 vpickve2gr.b $r30, $vr29, 13
    \\e690f372 vpickve2gr.bu $r6, $vr7, 4
    \\27b9f772 vreplvei.b $vr7, $vr9, 14
    \\10a9f776 xvrepl128vei.b $xr16, $xr8, 10
    \\06d1eb72 vinsgr2vr.h $vr6, $r8, 4
    \\34d2ef72 vpickve2gr.h $r20, $vr17, 4
    \\b3c3f372 vpickve2gr.hu $r19, $vr29, 0
    \\46cdf772 vreplvei.h $vr6, $vr10, 3
    \\43d5f776 xvrepl128vei.h $xr3, $xr10, 5
    \\18e7eb72 vinsgr2vr.w $vr24, $r24, 1
    \\56e4ef72 vpickve2gr.w $r22, $vr2, 1
    \\72e0f372 vpickve2gr.wu $r18, $vr3, 0
    \\36e7f772 vreplvei.w $vr22, $vr25, 1
    \\efe0f776 xvrepl128vei.w $xr15, $xr7, 0
    \\4ef2eb72 vinsgr2vr.d $vr14, $r18, 0
    \\ccf6ef72 vpickve2gr.d $r12, $vr22, 1
    \\c3f3f372 vpickve2gr.du $r3, $vr30, 0
    \\bbf1f772 vreplvei.d $vr27, $vr13, 0
    \\4ef3f776 xvrepl128vei.d $xr14, $xr26, 0
    \\4bcfeb76 xvinsgr2vr.w $xr11, $r26, 3
    \\cdd3ef76 xvpickve2gr.w $r13, $xr30, 4
    \\72c6ff76 xvinsve0.w $xr18, $xr19, 1
    \\70c30377 xvpickve.w $xr16, $xr27, 0
    \\02c2f376 xvpickve2gr.wu $r2, $xr16, 0
    \\ede3eb76 xvinsgr2vr.d $xr13, $r31, 0
    \\cee7ef76 xvpickve2gr.d $r14, $xr30, 1
    \\65e4ff76 xvinsve0.d $xr5, $xr3, 1
    \\a6ef0377 xvpickve.d $xr6, $xr29, 3
    \\1fe9f376 xvpickve2gr.du $r31, $xr8, 2
    \\ab000777 xvreplve0.b $xr11, $xr5
    \\be800777 xvreplve0.h $xr30, $xr5
    \\45c30777 xvreplve0.w $xr5, $xr26
    \\77e10777 xvreplve0.d $xr23, $xr11
    \\5ff00777 xvreplve0.q $xr31, $xr2
    \\07119f76 vext2xv.h.b $xr7, $xr8
    \\e5169f76 vext2xv.w.b $xr5, $xr23
    \\16199f76 vext2xv.d.b $xr22, $xr8
    \\9d1f9f76 vext2xv.w.h $xr29, $xr28
    \\b8239f76 vext2xv.d.h $xr24, $xr29
    \\df269f76 vext2xv.d.w $xr31, $xr22
    \\8f299f76 vext2xv.hu.bu $xr15, $xr12
    \\0c2f9f76 vext2xv.wu.bu $xr12, $xr24
    \\c4339f76 vext2xv.du.bu $xr4, $xr30
    \\a9349f76 vext2xv.wu.hu $xr9, $xr5
    \\9f3b9f76 vext2xv.du.hu $xr31, $xr28
    \\c33c9f76 vext2xv.du.wu $xr3, $xr6
    \\988d9f76 xvhseli.d $xr24, $xr12, 3
    \\442d7d75 xvperm.w $xr4, $xr10, $xr11
    \\66fae877 xvpermi.d $xr6, $xr19, 62
    \\298aef77 xvpermi.q $xr9, $xr17, 226
    \\5983012c vld $vr25, $r26, 96
    \\7f6c6a2c vst $vr31, $r3, -1381
    \\151da22c xvld $xr21, $r8, -1913
    \\c39bc72c xvst $xr3, $r30, 486
    \\d97b4038 vldx $vr25, $r30, $r30
    \\361a4438 vstx $vr22, $r17, $r6
    \\e62f4838 xvldx $xr6, $r31, $r11
    \\75124c38 xvstx $xr21, $r19, $r4
    \\0a5a1330 vldrepl.d $vr10, $r16, 1712
    \\8cd21332 xvldrepl.d $xr12, $r20, 1952
    \\4f841331 vstelm.d $vr15, $r2, -248, 0
    \\1f321e33 xvstelm.d $xr31, $r16, -928, 3
    \\79d22430 vldrepl.w $vr25, $r19, 1232
    \\52042132 xvldrepl.w $xr18, $r2, 260
    \\46602f31 vstelm.w $vr6, $r2, -160, 3
    \\78b32333 xvstelm.w $xr24, $r27, -80, 0
    \\01214b30 vldrepl.h $vr1, $r8, 1424
    \\faf34f32 xvldrepl.h $xr26, $r31, 2040
    \\b4825e31 vstelm.h $vr20, $r21, -192, 7
    \\c1bc4033 xvstelm.h $xr1, $r6, 94, 0
    \\4651a530 vldrepl.b $vr6, $r10, -1708
    \\2b458f32 xvldrepl.b $xr11, $r9, 977
    \\1702a831 vstelm.b $vr23, $r16, 0, 10
    \\8625eb33 xvstelm.b $xr6, $r12, -55, 26
    \\6e4a5838 amcas.b $r14, $r18, $r19
    \\6f255a38 amcas_db.b $r15, $r9, $r11
    \\1f7a5c38 amswap.b $r31, $r30, $r16
    \\c85b5d38 amadd.b $r8, $r22, $r30
    \\b4735e38 amswap_db.b $r20, $r28, $r29
    \\dd585f38 amadd_db.b $r29, $r22, $r6
    \\4fc65838 amcas.h $r15, $r17, $r18
    \\3eab5a38 amcas_db.h $r30, $r10, $r25
    \\06fb5c38 amswap.h $r6, $r30, $r24
    \\4ba25d38 amadd.h $r11, $r8, $r18
    \\d3b45e38 amswap_db.h $r19, $r13, $r6
    \\77fd5f38 amadd_db.h $r23, $r31, $r11
    \\8a545738 sc.q $r10, $r21, $r4
    \\d5825738 llacq.w $r21, $r22
    \\81855738 screl.w $r1, $r12
    \\508a5738 llacq.d $r16, $r18
    \\048e5738 screl.d $r4, $r16
    \\d86b2400 crc.w.b.w $r24, $r30, $r26
    \\b1362600 crcc.w.b.w $r17, $r21, $r13
    \\36587838 ldgt.b $r22, $r1, $r22
    \\b0257a38 ldle.b $r16, $r13, $r9
    \\70727c38 stgt.b $r16, $r19, $r28
    \\753e7e38 stle.b $r21, $r19, $r15
    \\62004806 iocsrrd.b $r2, $r3
    \\0b124806 iocsrwr.b $r11, $r16
    \\158a2400 crc.w.h.w $r21, $r16, $r2
    \\b5842600 crcc.w.h.w $r21, $r5, $r1
    \\49be7838 ldgt.h $r9, $r18, $r15
    \\62a47a38 ldle.h $r2, $r3, $r9
    \\5aa07c38 stgt.h $r26, $r2, $r8
    \\73b77e38 stle.h $r19, $r27, $r13
    \\5a044806 iocsrrd.h $r26, $r2
    \\e9144806 iocsrwr.h $r9, $r7
    \\bd462500 crc.w.w.w $r29, $r21, $r17
    \\c4312700 crcc.w.w.w $r4, $r14, $r12
    \\527c7938 ldgt.w $r18, $r2, $r31
    \\03727b38 ldle.w $r3, $r16, $r28
    \\b0287d38 stgt.w $r16, $r5, $r10
    \\6b5b7f38 stle.w $r11, $r27, $r22
    \\310a4806 iocsrrd.w $r17, $r17
    \\cb1b4806 iocsrwr.w $r11, $r30
    \\a79e2500 crc.w.d.w $r7, $r21, $r7
    \\77bf2700 crcc.w.d.w $r23, $r27, $r15
    \\5ad97938 ldgt.d $r26, $r10, $r22
    \\bed87b38 ldle.d $r30, $r5, $r22
    \\48e37d38 stgt.d $r8, $r26, $r24
    \\37e97f38 stle.d $r23, $r9, $r26
    \\4a0f4806 iocsrrd.d $r10, $r26
    \\dd1c4806 iocsrwr.d $r29, $r6
    \\64437438 fldgt.s $f4, $r27, $r16
    \\ea227538 fldle.s $f10, $r23, $r8
    \\c26b7638 fstgt.s $f2, $r30, $r26
    \\e1477738 fstle.s $f1, $r31, $r17
    \\76c10c01 fmaxa.s $f22, $f11, $f16
    \\bad20e01 fmina.s $f26, $f21, $f20
    \\d6771401 frecipe.s $f22, $f30
    \\cd871401 frsqrte.s $f13, $f30
    \\bff27438 fldgt.d $f31, $r21, $r28
    \\c39a7538 fldle.d $f3, $r22, $r6
    \\24a97638 fstgt.d $f4, $r9, $r10
    \\bca97738 fstle.d $f28, $r13, $r10
    \\c9500d01 fmaxa.d $f9, $f6, $f20
    \\37670f01 fmina.d $f23, $f25, $f25
    \\e97a1401 frecipe.d $f9, $f23
    \\b48a1401 frsqrte.d $f20, $f21
    \\a0600100 asrtle.d $r5, $r24
    \\00db0100 asrtgt.d $r24, $r22
    \\c3712c38 preldx 3, $r14, $r28
    \\3a7f1206 cacop 26, $r25, 1183
    \\60a64906 invtlb 0, $r19, $r9
    \\1fee4306 lddir $r31, $r16, 251
    \\00114706 ldpte $r8, 196
    \\17600000 rdcntvl.w $r23
    \\0c640000 rdcntvh.w $r12
    \\40600000 rdcntid.w $r2
    \\00204806 tlbclr
    \\00244806 tlbflush
    \\00284806 tlbsrch
    \\002c4806 tlbrd
    \\00304806 tlbwr
    \\00344806 tlbfill
    \\01244806 gtlbflush
    \\dc852a00 dbcl 1500
    \\39a92b00 hvcl 10553
    \\10187505 gcsrrd $r16, 7494
    \\28403c05 gcsrwr $r8, 3856
    \\b7d0dc05 gcsrxchg $r23, $r5, 14132
    \\eb253000 adc.b $r11, $r15, $r9
    \\d7043200 sbc.b $r23, $r6, $r1
    \\35593400 rcr.b $r21, $r9, $r22
    \\f9275000 rcri.b $r25, $r31, 1
    \\6bf93000 adc.h $r11, $r11, $r30
    \\c2873200 sbc.h $r2, $r30, $r1
    \\4afe3400 rcr.h $r10, $r18, $r31
    \\93665000 rcri.h $r19, $r20, 9
    \\ff653100 adc.w $r31, $r15, $r25
    \\62113300 sbc.w $r2, $r11, $r4
    \\e9443500 rcr.w $r9, $r7, $r17
    \\70885000 rcri.w $r16, $r3, 2
    \\84df3100 adc.d $r4, $r28, $r23
    \\52c03300 sbc.d $r18, $r2, $r16
    \\19c73500 rcr.d $r25, $r24, $r17
    \\48655100 rcri.d $r8, $r10, 25
    \\7e321a00 rotr.b $r30, $r19, $r12
    \\c8354c00 rotri.b $r8, $r14, 5
    \\6dac1a00 rotr.h $r13, $r3, $r11
    \\e26f4c00 rotri.h $r2, $r31, 11
    \\2a2a2900 addu12i.w $r10, $r17, 10
    \\c7213e2e ldl.w $r7, $r14, -120
    \\1a1e6a2e ldr.w $r26, $r16, -1401
    \\c46d172f stl.w $r4, $r14, 1499
    \\d03e552f str.w $r16, $r22, 1359
    \\b9822900 addu12i.d $r25, $r21, 0
    \\53b6952e ldl.d $r19, $r18, 1389
    \\212eeb2e ldr.d $r1, $r17, -1333
    \\c748a72f stl.d $r7, $r6, -1582
    \\b480f72f str.d $r20, $r5, -544
    \\32e11401 fcvt.ld.d $f18, $f9
    \\1ae71401 fcvt.ud.d $f26, $f24
    \\137b1501 fcvt.d.ld $f19, $f24, $f30
    \\4100002c vld $vr1, $r2, 0
    \\7f00e02c xvst $xr31, $sp, -2048
    \\83005030 vldrepl.h $vr3, $a0, -2048
    \\83fcfd33 xvstelm.b $xr3, $a0, 127, 31
;
