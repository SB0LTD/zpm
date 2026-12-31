//! Known encodings of the vector instructions of x86, one a line: the bytes and the text. Plain data; the
//! bytes were checked against another assembler.

pub const att =
    \\62f16c0858cb {evex} vaddps %xmm3, %xmm2, %xmm1
    \\62616c10580b vaddps (%rbx){1to4}, %xmm18, %xmm25
    \\62616c20584d80 vaddps -4096(%rbp), %ymm18, %ymm25
    \\62616c30588b00020000 vaddps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62616c40588c8a41000000 vaddps 65(%rdx,%rcx,4), %zmm18, %zmm25
    \\62416c7058cc vaddps {rz-sae}, %zmm12, %zmm18, %zmm25
    \\6261ed005808 vaddpd (%rax), %xmm18, %xmm25
    \\6261ed10580b vaddpd (%rbx){1to2}, %xmm18, %xmm25
    \\62118da6584c8c03 vaddpd 96(%r12,%r9,4), %ymm30, %ymm9{%k6}{z}
    \\6261ed30588b00040000 vaddpd 1024(%rbx){1to4}, %ymm18, %ymm25
    \\62118d46584c8c03 vaddpd 192(%r12,%r9,4), %zmm30, %zmm9{%k6}
    \\6261ed50580b vaddpd (%rbx){1to8}, %zmm18, %zmm25
    \\62416e7058cc vaddss {rz-sae}, %xmm12, %xmm18, %xmm25
    \\62416e5058cc vaddss {ru-sae}, %xmm12, %xmm18, %xmm25
    \\62118f06584c8c03 vaddsd 24(%r12,%r9,4), %xmm30, %xmm9{%k6}
    \\6241ef7058cc vaddsd {rz-sae}, %xmm12, %xmm18, %xmm25
    \\62456c00584c9d7f vaddph 2032(%r13,%rbx,4), %xmm18, %xmm25
    \\62656c10584b7f vaddph 254(%rbx){1to8}, %xmm18, %xmm25
    \\62656c30588b00010000 vaddph 256(%rbx){1to16}, %ymm18, %ymm25
    \\62656c30580b vaddph (%rbx){1to16}, %ymm18, %ymm25
    \\62056c40584c8c03 vaddph 192(%r12,%r9,4), %zmm18, %zmm25
    \\62456c3058cc vaddph {rd-sae}, %zmm12, %zmm18, %zmm25
    \\62656e005808 vaddsh (%rax), %xmm18, %xmm25
    \\62456e7058cc vaddsh {rz-sae}, %xmm12, %xmm18, %xmm25
    \\62310c8259cf vmulps %xmm23, %xmm30, %xmm9{%k2}{z}
    \\62616c10590b vmulps (%rbx){1to4}, %xmm18, %xmm25
    \\62110c26594c8c03 vmulps 96(%r12,%r9,4), %ymm30, %ymm9{%k6}
    \\62616c30598b00020000 vmulps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62616c50594b7f vmulps 508(%rbx){1to16}, %zmm18, %zmm25
    \\62416c1059cc vmulps {rn-sae}, %zmm12, %zmm18, %zmm25
    \\6261ed00598c9400080000 vmulpd 2048(%rsp,%rdx,4), %xmm18, %xmm25
    \\6261ed10590b vmulpd (%rbx){1to2}, %xmm18, %xmm25
    \\62f1ed2859cb {evex} vmulpd %ymm3, %ymm2, %ymm1
    \\6261ed30598b00040000 vmulpd 1024(%rbx){1to4}, %ymm18, %ymm25
    \\6261ed50598b00040000 vmulpd 1024(%rbx){1to8}, %zmm18, %zmm25
    \\6241ed3059cc vmulpd {rd-sae}, %zmm12, %zmm18, %zmm25
    \\62416e5059cc vmulss {ru-sae}, %xmm12, %xmm18, %xmm25
    \\6261ef00598c8a09000000 vmulsd 9(%rdx,%rcx,4), %xmm18, %xmm25
    \\6241ef7059cc vmulsd {rz-sae}, %xmm12, %xmm18, %xmm25
    \\62150c86594c8c03 vmulph 48(%r12,%r9,4), %xmm30, %xmm9{%k6}{z}
    \\62656c10594b7f vmulph 254(%rbx){1to8}, %xmm18, %xmm25
    \\62456c2559cc vmulph %ymm12, %ymm18, %ymm25{%k5}
    \\62656c30590b vmulph (%rbx){1to16}, %ymm18, %ymm25
    \\62656c40598c8a41000000 vmulph 65(%rdx,%rcx,4), %zmm18, %zmm25
    \\62656c50594b7f vmulph 254(%rbx){1to32}, %zmm18, %zmm25
    \\62456e7059cc vmulsh {rz-sae}, %xmm12, %xmm18, %xmm25
    \\62416c005c4c9d7f vsubps 2032(%r13,%rbx,4), %xmm18, %xmm25
    \\62616c105c0b vsubps (%rbx){1to4}, %xmm18, %xmm25
    \\62616c305c8b00020000 vsubps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62310c405ccf vsubps %zmm23, %zmm30, %zmm9
    \\62616c505c0b vsubps (%rbx){1to16}, %zmm18, %zmm25
    \\6261ed105c0b vsubpd (%rbx){1to2}, %xmm18, %xmm25
    \\62318da25ccf vsubpd %ymm23, %ymm30, %ymm9{%k2}{z}
    \\6261ed305c8b00040000 vsubpd 1024(%rbx){1to4}, %ymm18, %ymm25
    \\6241ed455ccc vsubpd %zmm12, %zmm18, %zmm25{%k5}
    \\6261ed505c4b7f vsubpd 1016(%rbx){1to8}, %zmm18, %zmm25
    \\62416e305ccc vsubss {rd-sae}, %xmm12, %xmm18, %xmm25
    \\62416e505ccc vsubss {ru-sae}, %xmm12, %xmm18, %xmm25
    \\6261ef005c8c9400040000 vsubsd 1024(%rsp,%rdx,4), %xmm18, %xmm25
    \\6241ef705ccc vsubsd {rz-sae}, %xmm12, %xmm18, %xmm25
    \\62f56c085ccb vsubph %xmm3, %xmm2, %xmm1
    \\62656c105c4b7f vsubph 254(%rbx){1to8}, %xmm18, %xmm25
    \\62656c205c4d80 vsubph -4096(%rbp), %ymm18, %ymm25
    \\62656c305c0b vsubph (%rbx){1to16}, %ymm18, %ymm25
    \\62656c505c4b7f vsubph 254(%rbx){1to32}, %zmm18, %zmm25
    \\62456c505ccc vsubph {ru-sae}, %zmm12, %zmm18, %zmm25
    \\62456e505ccc vsubsh {ru-sae}, %xmm12, %xmm18, %xmm25
    \\62456e705ccc vsubsh {rz-sae}, %xmm12, %xmm18, %xmm25
    \\62110c865e4c8c03 vdivps 48(%r12,%r9,4), %xmm30, %xmm9{%k6}{z}
    \\62616c105e0b vdivps (%rbx){1to4}, %xmm18, %xmm25
    \\62416c255ecc vdivps %ymm12, %ymm18, %ymm25{%k5}
    \\62616c305e8b00020000 vdivps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62416c305ecc vdivps {rd-sae}, %zmm12, %zmm18, %zmm25
    \\6241ed005ecc vdivpd %xmm12, %xmm18, %xmm25
    \\6261ed105e0b vdivpd (%rbx){1to2}, %xmm18, %xmm25
    \\6241ed205e4c9d7f vdivpd 4064(%r13,%rbx,4), %ymm18, %ymm25
    \\6261ed305e8b00040000 vdivpd 1024(%rbx){1to4}, %ymm18, %ymm25
    \\6241ed505ecc vdivpd {ru-sae}, %zmm12, %zmm18, %zmm25
    \\62416e105ecc vdivss {rn-sae}, %xmm12, %xmm18, %xmm25
    \\62416e505ecc vdivss {ru-sae}, %xmm12, %xmm18, %xmm25
    \\6241ef005e4c9d7f vdivsd 1016(%r13,%rbx,4), %xmm18, %xmm25
    \\6241ef705ecc vdivsd {rz-sae}, %xmm12, %xmm18, %xmm25
    \\62350c825ecf vdivph %xmm23, %xmm30, %xmm9{%k2}{z}
    \\62656c105e4b7f vdivph 254(%rbx){1to8}, %xmm18, %xmm25
    \\62150c265e4c8c03 vdivph 96(%r12,%r9,4), %ymm30, %ymm9{%k6}
    \\62656c305e0b vdivph (%rbx){1to16}, %ymm18, %ymm25
    \\62350c405ecf vdivph %zmm23, %zmm30, %zmm9
    \\62656c505e8b00010000 vdivph 256(%rbx){1to32}, %zmm18, %zmm25
    \\62456e305ecc vdivsh {rd-sae}, %xmm12, %xmm18, %xmm25
    \\62456e705ecc vdivsh {rz-sae}, %xmm12, %xmm18, %xmm25
    \\62f16c085dcb {evex} vminps %xmm3, %xmm2, %xmm1
    \\62616c105d0b vminps (%rbx){1to4}, %xmm18, %xmm25
    \\62616c205d4d80 vminps -4096(%rbp), %ymm18, %ymm25
    \\62616c305d8b00020000 vminps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62616c405d8c9400200000 vminps 8192(%rsp,%rdx,4), %zmm18, %zmm25
    \\62616c505d4b7f vminps 508(%rbx){1to16}, %zmm18, %zmm25
    \\6261ed005d08 vminpd (%rax), %xmm18, %xmm25
    \\6261ed105d0b vminpd (%rbx){1to2}, %xmm18, %xmm25
    \\62118da65d4c8c03 vminpd 96(%r12,%r9,4), %ymm30, %ymm9{%k6}{z}
    \\6261ed305d8b00040000 vminpd 1024(%rbx){1to4}, %ymm18, %ymm25
    \\6261ed505d0b vminpd (%rbx){1to8}, %zmm18, %zmm25
    \\62f16e085dcb {evex} vminss %xmm3, %xmm2, %xmm1
    \\62416e105dcc vminss {sae}, %xmm12, %xmm18, %xmm25
    \\6201ef005d4c8c03 vminsd 24(%r12,%r9,4), %xmm18, %xmm25
    \\6241ef105dcc vminsd {sae}, %xmm12, %xmm18, %xmm25
    \\62456c005d4c9d7f vminph 2032(%r13,%rbx,4), %xmm18, %xmm25
    \\62656c105d4b7f vminph 254(%rbx){1to8}, %xmm18, %xmm25
    \\62656c305d8b00010000 vminph 256(%rbx){1to16}, %ymm18, %ymm25
    \\62656c305d0b vminph (%rbx){1to16}, %ymm18, %ymm25
    \\62656c505d4b7f vminph 254(%rbx){1to32}, %zmm18, %zmm25
    \\62056e005d4c8c03 vminsh 6(%r12,%r9,4), %xmm18, %xmm25
    \\62456e105dcc vminsh {sae}, %xmm12, %xmm18, %xmm25
    \\62310c825fcf vmaxps %xmm23, %xmm30, %xmm9{%k2}{z}
    \\62616c105f0b vmaxps (%rbx){1to4}, %xmm18, %xmm25
    \\62110c265f4c8c03 vmaxps 96(%r12,%r9,4), %ymm30, %ymm9{%k6}
    \\62616c305f8b00020000 vmaxps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62416c405f4c9d7f vmaxps 8128(%r13,%rbx,4), %zmm18, %zmm25
    \\62616c505f4b7f vmaxps 508(%rbx){1to16}, %zmm18, %zmm25
    \\6261ed005f8c9400080000 vmaxpd 2048(%rsp,%rdx,4), %xmm18, %xmm25
    \\6261ed105f0b vmaxpd (%rbx){1to2}, %xmm18, %xmm25
    \\62f1ed285fcb {evex} vmaxpd %ymm3, %ymm2, %ymm1
    \\6261ed305f8b00040000 vmaxpd 1024(%rbx){1to4}, %ymm18, %ymm25
    \\62118dc65f4c8c03 vmaxpd 192(%r12,%r9,4), %zmm30, %zmm9{%k6}{z}
    \\6261ed505f0b vmaxpd (%rbx){1to8}, %zmm18, %zmm25
    \\62f16e085fcb {evex} vmaxss %xmm3, %xmm2, %xmm1
    \\62416e105fcc vmaxss {sae}, %xmm12, %xmm18, %xmm25
    \\6201ef005f4c8c03 vmaxsd 24(%r12,%r9,4), %xmm18, %xmm25
    \\6241ef105fcc vmaxsd {sae}, %xmm12, %xmm18, %xmm25
    \\62150c865f4c8c03 vmaxph 48(%r12,%r9,4), %xmm30, %xmm9{%k6}{z}
    \\62656c105f4b7f vmaxph 254(%rbx){1to8}, %xmm18, %xmm25
    \\62456c255fcc vmaxph %ymm12, %ymm18, %ymm25{%k5}
    \\62656c305f0b vmaxph (%rbx){1to16}, %ymm18, %ymm25
    \\62656c505f0b vmaxph (%rbx){1to32}, %zmm18, %zmm25
    \\62656c505f4b7f vmaxph 254(%rbx){1to32}, %zmm18, %zmm25
    \\62056e005f4c8c03 vmaxsh 6(%r12,%r9,4), %xmm18, %xmm25
    \\62456e105fcc vmaxsh {sae}, %xmm12, %xmm18, %xmm25
    \\62416c00544c9d7f vandps 2032(%r13,%rbx,4), %xmm18, %xmm25
    \\62616c10540b vandps (%rbx){1to4}, %xmm18, %xmm25
    \\62616c30548b00020000 vandps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62016c40544c8c03 vandps 192(%r12,%r9,4), %zmm18, %zmm25
    \\62616c50544b7f vandps 508(%rbx){1to16}, %zmm18, %zmm25
    \\6261ed10540b vandpd (%rbx){1to2}, %xmm18, %xmm25
    \\62318da254cf vandpd %ymm23, %ymm30, %ymm9{%k2}{z}
    \\6261ed30548b00040000 vandpd 1024(%rbx){1to4}, %ymm18, %ymm25
    \\62118d46544c8c03 vandpd 192(%r12,%r9,4), %zmm30, %zmm9{%k6}
    \\6261ed50544b7f vandpd 1016(%rbx){1to8}, %zmm18, %zmm25
    \\62310c0055cf vandnps %xmm23, %xmm30, %xmm9
    \\62616c10550b vandnps (%rbx){1to4}, %xmm18, %xmm25
    \\62616c20558c9400100000 vandnps 4096(%rsp,%rdx,4), %ymm18, %ymm25
    \\62616c30558b00020000 vandnps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62f16c4855cb vandnps %zmm3, %zmm2, %zmm1
    \\62616c50554b7f vandnps 508(%rbx){1to16}, %zmm18, %zmm25
    \\6261ed00554d80 vandnpd -2048(%rbp), %xmm18, %xmm25
    \\6261ed10550b vandnpd (%rbx){1to2}, %xmm18, %xmm25
    \\6261ed30554b7f vandnpd 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6261ed30558b00040000 vandnpd 1024(%rbx){1to4}, %ymm18, %ymm25
    \\6261ed405508 vandnpd (%rax), %zmm18, %zmm25
    \\6261ed50554b7f vandnpd 1016(%rbx){1to8}, %zmm18, %zmm25
    \\62110c86564c8c03 vorps 48(%r12,%r9,4), %xmm30, %xmm9{%k6}{z}
    \\62616c10560b vorps (%rbx){1to4}, %xmm18, %xmm25
    \\62416c2556cc vorps %ymm12, %ymm18, %ymm25{%k5}
    \\62616c30568b00020000 vorps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62616c40568c8a41000000 vorps 65(%rdx,%rcx,4), %zmm18, %zmm25
    \\62616c50564b7f vorps 508(%rbx){1to16}, %zmm18, %zmm25
    \\6241ed0056cc vorpd %xmm12, %xmm18, %xmm25
    \\6261ed10560b vorpd (%rbx){1to2}, %xmm18, %xmm25
    \\6241ed20564c9d7f vorpd 4064(%r13,%rbx,4), %ymm18, %ymm25
    \\6261ed30568b00040000 vorpd 1024(%rbx){1to4}, %ymm18, %ymm25
    \\6261ed50568b00040000 vorpd 1024(%rbx){1to8}, %zmm18, %zmm25
    \\6261ed50564b7f vorpd 1016(%rbx){1to8}, %zmm18, %zmm25
    \\62016c00574c8c03 vxorps 48(%r12,%r9,4), %xmm18, %xmm25
    \\62616c10570b vxorps (%rbx){1to4}, %xmm18, %xmm25
    \\62616c30570b vxorps (%rbx){1to8}, %ymm18, %ymm25
    \\62616c30578b00020000 vxorps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62310cc257cf vxorps %zmm23, %zmm30, %zmm9{%k2}{z}
    \\62616c50574b7f vxorps 508(%rbx){1to16}, %zmm18, %zmm25
    \\62118d06574c8c03 vxorpd 48(%r12,%r9,4), %xmm30, %xmm9{%k6}
    \\6261ed10570b vxorpd (%rbx){1to2}, %xmm18, %xmm25
    \\62318d2057cf vxorpd %ymm23, %ymm30, %ymm9
    \\6261ed30578b00040000 vxorpd 1024(%rbx){1to4}, %ymm18, %ymm25
    \\6261ed40578c9400200000 vxorpd 8192(%rsp,%rdx,4), %zmm18, %zmm25
    \\6261ed50574b7f vxorpd 1016(%rbx){1to8}, %zmm18, %zmm25
    \\62f16c0814cb {evex} vunpcklps %xmm3, %xmm2, %xmm1
    \\62616c10140b vunpcklps (%rbx){1to4}, %xmm18, %xmm25
    \\62616c20144d80 vunpcklps -4096(%rbp), %ymm18, %ymm25
    \\62616c30148b00020000 vunpcklps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62616c50144b7f vunpcklps 508(%rbx){1to16}, %zmm18, %zmm25
    \\6261ed001408 vunpcklpd (%rax), %xmm18, %xmm25
    \\6261ed10140b vunpcklpd (%rbx){1to2}, %xmm18, %xmm25
    \\62118da6144c8c03 vunpcklpd 96(%r12,%r9,4), %ymm30, %ymm9{%k6}{z}
    \\6261ed30148b00040000 vunpcklpd 1024(%rbx){1to4}, %ymm18, %ymm25
    \\6241ed4514cc vunpcklpd %zmm12, %zmm18, %zmm25{%k5}
    \\6261ed50144b7f vunpcklpd 1016(%rbx){1to8}, %zmm18, %zmm25
    \\62616c00158c8a11000000 vunpckhps 17(%rdx,%rcx,4), %xmm18, %xmm25
    \\62616c10150b vunpckhps (%rbx){1to4}, %xmm18, %xmm25
    \\62416c2015cc vunpckhps %ymm12, %ymm18, %ymm25
    \\62616c30158b00020000 vunpckhps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62416c40154c9d7f vunpckhps 8128(%r13,%rbx,4), %zmm18, %zmm25
    \\62616c50154b7f vunpckhps 508(%rbx){1to16}, %zmm18, %zmm25
    \\6261ed10158b00040000 vunpckhpd 1024(%rbx){1to2}, %xmm18, %xmm25
    \\6261ed10150b vunpckhpd (%rbx){1to2}, %xmm18, %xmm25
    \\6201ed20154c8c03 vunpckhpd 96(%r12,%r9,4), %ymm18, %ymm25
    \\6261ed30158b00040000 vunpckhpd 1024(%rbx){1to4}, %ymm18, %ymm25
    \\6261ed50150b vunpckhpd (%rbx){1to8}, %zmm18, %zmm25
    \\6261ed50154b7f vunpckhpd 1016(%rbx){1to8}, %zmm18, %zmm25
    \\62117c8a51ce vsqrtps %xmm30, %xmm9{%k2}{z}
    \\62617c18510b vsqrtps (%rbx){1to4}, %xmm25
    \\62117c2e514c8c03 vsqrtps 96(%r12,%r9,4), %ymm9{%k6}
    \\62617c38518b00020000 vsqrtps 512(%rbx){1to8}, %ymm25
    \\62017c48514c8c03 vsqrtps 192(%r12,%r9,4), %zmm25
    \\62617c58510b vsqrtps (%rbx){1to16}, %zmm25
    \\6261fd08518c9400080000 vsqrtpd 2048(%rsp,%rdx,4), %xmm25
    \\6261fd18510b vsqrtpd (%rbx){1to2}, %xmm25
    \\62f1fd2851ca {evex} vsqrtpd %ymm2, %ymm1
    \\6261fd38518b00040000 vsqrtpd 1024(%rbx){1to4}, %ymm25
    \\6261fd48514d80 vsqrtpd -8192(%rbp), %zmm25
    \\6261fd58514b7f vsqrtpd 1016(%rbx){1to8}, %zmm25
    \\62657c18514b7f vsqrtph 254(%rbx){1to8}, %xmm25
    \\62657c18510b vsqrtph (%rbx){1to8}, %xmm25
    \\62657c285108 vsqrtph (%rax), %ymm25
    \\62657c38518b00010000 vsqrtph 256(%rbx){1to16}, %ymm25
    \\62457c48514c9d7f vsqrtph 8128(%r13,%rbx,4), %zmm25
    \\62657c58518b00010000 vsqrtph 256(%rbx){1to32}, %zmm25
    \\62416e0551cc vsqrtss %xmm12, %xmm18, %xmm25{%k5}
    \\62416e3051cc vsqrtss {rd-sae}, %xmm12, %xmm18, %xmm25
    \\6201ef00514c8c03 vsqrtsd 24(%r12,%r9,4), %xmm18, %xmm25
    \\6241ef5051cc vsqrtsd {ru-sae}, %xmm12, %xmm18, %xmm25
    \\62f56e0851cb vsqrtsh %xmm3, %xmm2, %xmm1
    \\62456e7051cc vsqrtsh {rz-sae}, %xmm12, %xmm18, %xmm25
    \\62416c00c64c9d7f07 vshufps $7, 2032(%r13,%rbx,4), %xmm18, %xmm25
    \\62616c10c60b07 vshufps $7, (%rbx){1to4}, %xmm18, %xmm25
    \\62616c30c68b0002000007 vshufps $7, 512(%rbx){1to8}, %ymm18, %ymm25
    \\62016c40c64c8c0307 vshufps $7, 192(%r12,%r9,4), %zmm18, %zmm25
    \\62616c50c64b7f07 vshufps $7, 508(%rbx){1to16}, %zmm18, %zmm25
    \\6261ed10c60b07 vshufpd $7, (%rbx){1to2}, %xmm18, %xmm25
    \\62318da2c6cf01 vshufpd $1, %ymm23, %ymm30, %ymm9{%k2}{z}
    \\6261ed30c68b0004000007 vshufpd $7, 1024(%rbx){1to4}, %ymm18, %ymm25
    \\62118d46c64c8c0307 vshufpd $7, 192(%r12,%r9,4), %zmm30, %zmm9{%k6}
    \\6261ed50c64b7f07 vshufpd $7, 1016(%rbx){1to8}, %zmm18, %zmm25
    \\62f16c08c2cb05 vcmpps $5, %xmm3, %xmm2, %k1
    \\62f16c10c20b07 vcmpps $7, (%rbx){1to4}, %xmm18, %k1
    \\62d16c20c24c9d7f07 vcmpps $7, 4064(%r13,%rbx,4), %ymm18, %k1
    \\62f16c30c28b0002000007 vcmpps $7, 512(%rbx){1to8}, %ymm18, %k1
    \\62910c46c24c8c0307 vcmpps $7, 192(%r12,%r9,4), %zmm30, %k1{%k6}
    \\62d16c10c2cc01 vcmpps $1, {sae}, %zmm12, %zmm18, %k1
    \\62d1ed00c24c9d7f07 vcmppd $7, 2032(%r13,%rbx,4), %xmm18, %k1
    \\62f1ed10c20b07 vcmppd $7, (%rbx){1to2}, %xmm18, %k1
    \\62f1ed28c2cb05 vcmppd $5, %ymm3, %ymm2, %k1
    \\62f1ed30c28b0004000007 vcmppd $7, 1024(%rbx){1to4}, %ymm18, %k1
    \\62b18d40c2cf05 vcmppd $5, %zmm23, %zmm30, %k1
    \\62f1ed50c28b0004000007 vcmppd $7, 1024(%rbx){1to8}, %zmm18, %k1
    \\62f36c08c2cb05 vcmpph $5, %xmm3, %xmm2, %k1
    \\62f36c10c20b07 vcmpph $7, (%rbx){1to8}, %xmm18, %k1
    \\62d36c20c24c9d7f07 vcmpph $7, 4064(%r13,%rbx,4), %ymm18, %k1
    \\62f36c30c28b0001000007 vcmpph $7, 256(%rbx){1to16}, %ymm18, %k1
    \\62d36c40c24c9d7f07 vcmpph $7, 8128(%r13,%rbx,4), %zmm18, %k1
    \\62f36c50c24b7f07 vcmpph $7, 254(%rbx){1to32}, %zmm18, %k1
    \\62f16e00c28c940002000007 vcmpss $7, 512(%rsp,%rdx,4), %xmm18, %k1
    \\62d16e10c2cc01 vcmpss $1, {sae}, %xmm12, %xmm18, %k1
    \\62d1ef10c2cc01 vcmpsd $1, {sae}, %xmm12, %xmm18, %k1
    \\62930e06c24c8c0307 vcmpsh $7, 6(%r12,%r9,4), %xmm30, %k1{%k6}
    \\62d36e10c2cc01 vcmpsh $1, {sae}, %xmm12, %xmm18, %k1
    \\62617c082f4d80 vcomiss -512(%rbp), %xmm25
    \\62217c182fca vcomiss {sae}, %xmm18, %xmm25
    \\6221fd182fca vcomisd {sae}, %xmm18, %xmm25
    \\62f57c082fca vcomish %xmm2, %xmm1
    \\62257c182fca vcomish {sae}, %xmm18, %xmm25
    \\62417c082e4c9d7f vucomiss 508(%r13,%rbx,4), %xmm25
    \\62217c182eca vucomiss {sae}, %xmm18, %xmm25
    \\6261fd082e08 vucomisd (%rax), %xmm25
    \\6221fd182eca vucomisd {sae}, %xmm18, %xmm25
    \\62257c082eca vucomish %xmm18, %xmm25
    \\62257c182eca vucomish {sae}, %xmm18, %xmm25
    \\62617c08284d80 vmovaps -2048(%rbp), %xmm25
    \\62217c2828ca vmovaps %ymm18, %ymm25
    \\62417c48284c9d7f vmovaps 8128(%r13,%rbx,4), %zmm25
    \\62e17c082910 vmovaps %xmm18, (%rax)
    \\62e17c282910 vmovaps %ymm18, (%rax)
    \\62e17c482910 vmovaps %zmm18, (%rax)
    \\6261fd08288c8a11000000 vmovapd 17(%rdx,%rcx,4), %xmm25
    \\6211fdaa28ce vmovapd %ymm30, %ymm9{%k2}{z}
    \\6211fd4e284c8c03 vmovapd 192(%r12,%r9,4), %zmm9{%k6}
    \\62e1fd082910 vmovapd %xmm18, (%rax)
    \\62e1fd282910 vmovapd %ymm18, (%rax)
    \\62e1fd482910 vmovapd %zmm18, (%rax)
    \\62f17c0810ca {evex} vmovups %xmm2, %xmm1
    \\62617c28104d80 vmovups -4096(%rbp), %ymm25
    \\62217c4810ca vmovups %zmm18, %zmm25
    \\62e17c081110 vmovups %xmm18, (%rax)
    \\62e17c281110 vmovups %ymm18, (%rax)
    \\62e17c481110 vmovups %zmm18, (%rax)
    \\6221fd0d10ca vmovupd %xmm18, %xmm25{%k5}
    \\6261fd28108c8a21000000 vmovupd 33(%rdx,%rcx,4), %ymm25
    \\6211fdca10ce vmovupd %zmm30, %zmm9{%k2}{z}
    \\62e1fd081110 vmovupd %xmm18, (%rax)
    \\62e1fd281110 vmovupd %ymm18, (%rax)
    \\62e1fd481110 vmovupd %zmm18, (%rax)
    \\62017d086f4c8c03 vmovdqa32 48(%r12,%r9,4), %xmm25
    \\62f17d286fca vmovdqa32 %ymm2, %ymm1
    \\62617d486f4d80 vmovdqa32 -8192(%rbp), %zmm25
    \\62e17d087f10 vmovdqa32 %xmm18, (%rax)
    \\62e17d287f10 vmovdqa32 %ymm18, (%rax)
    \\62e17d487f10 vmovdqa32 %zmm18, (%rax)
    \\6261fd086f8c9400080000 vmovdqa64 2048(%rsp,%rdx,4), %xmm25
    \\6221fd2d6fca vmovdqa64 %ymm18, %ymm25{%k5}
    \\6261fd486f8c8a41000000 vmovdqa64 65(%rdx,%rcx,4), %zmm25
    \\62e1fd087f10 vmovdqa64 %xmm18, (%rax)
    \\62e1fd287f10 vmovdqa64 %ymm18, (%rax)
    \\62e1fd487f10 vmovdqa64 %zmm18, (%rax)
    \\62117e8e6f4c8c03 vmovdqu32 48(%r12,%r9,4), %xmm9{%k6}{z}
    \\62017e286f4c8c03 vmovdqu32 96(%r12,%r9,4), %ymm25
    \\62f17e486fca vmovdqu32 %zmm2, %zmm1
    \\62e17e087f10 vmovdqu32 %xmm18, (%rax)
    \\62e17e287f10 vmovdqu32 %ymm18, (%rax)
    \\62e17e487f10 vmovdqu32 %zmm18, (%rax)
    \\6211fe086fce vmovdqu64 %xmm30, %xmm9
    \\6261fe286f8c9400100000 vmovdqu64 4096(%rsp,%rdx,4), %ymm25
    \\6221fe4d6fca vmovdqu64 %zmm18, %zmm25{%k5}
    \\62e1fe087f10 vmovdqu64 %xmm18, (%rax)
    \\62e1fe287f10 vmovdqu64 %ymm18, (%rax)
    \\62e1fe487f10 vmovdqu64 %zmm18, (%rax)
    \\62617f086f08 vmovdqu8 (%rax), %xmm25
    \\62117fae6f4c8c03 vmovdqu8 96(%r12,%r9,4), %ymm9{%k6}{z}
    \\62017f486f4c8c03 vmovdqu8 192(%r12,%r9,4), %zmm25
    \\62e17f087f10 vmovdqu8 %xmm18, (%rax)
    \\62e17f287f10 vmovdqu8 %ymm18, (%rax)
    \\62e17f487f10 vmovdqu8 %zmm18, (%rax)
    \\6241ff086f4c9d7f vmovdqu16 2032(%r13,%rbx,4), %xmm25
    \\6211ff286fce vmovdqu16 %ymm30, %ymm9
    \\6261ff486f8c9400200000 vmovdqu16 8192(%rsp,%rdx,4), %zmm25
    \\62e1ff087f10 vmovdqu16 %xmm18, (%rax)
    \\62e1ff287f10 vmovdqu16 %ymm18, (%rax)
    \\62e1ff487f10 vmovdqu16 %zmm18, (%rax)
    \\62617e08108c9400020000 vmovss 512(%rsp,%rdx,4), %xmm25
    \\62e17e081110 vmovss %xmm18, (%rax)
    \\62310e0010cf vmovss %xmm23, %xmm30, %xmm9
    \\6201ff08104c8c03 vmovsd 24(%r12,%r9,4), %xmm25
    \\62e1ff081110 vmovsd %xmm18, (%rax)
    \\6241ef0510cc vmovsd %xmm12, %xmm18, %xmm25{%k5}
    \\62157e0e104c8c03 vmovsh 6(%r12,%r9,4), %xmm9{%k6}
    \\62e57e081110 vmovsh %xmm18, (%rax)
    \\62350e8210cf vmovsh %xmm23, %xmm30, %xmm9{%k2}{z}
    \\6261ff08128c9400040000 vmovddup 1024(%rsp,%rdx,4), %xmm25
    \\6221ff2d12ca vmovddup %ymm18, %ymm25{%k5}
    \\6261ff48128c8a41000000 vmovddup 65(%rdx,%rcx,4), %zmm25
    \\62117e8a16ce vmovshdup %xmm30, %xmm9{%k2}{z}
    \\62117e2e164c8c03 vmovshdup 96(%r12,%r9,4), %ymm9{%k6}
    \\62617e481608 vmovshdup (%rax), %zmm25
    \\62117e8e124c8c03 vmovsldup 48(%r12,%r9,4), %xmm9{%k6}{z}
    \\62017e28124c8c03 vmovsldup 96(%r12,%r9,4), %ymm25
    \\62f17e4812ca vmovsldup %zmm2, %zmm1
    \\62f16c0812cb {evex} vmovhlps %xmm3, %xmm2, %xmm1
    \\62416c0016cc vmovlhps %xmm12, %xmm18, %xmm25
    \\62616c00124d80 vmovlps -1024(%rbp), %xmm18, %xmm25
    \\62c17c0813549d7f vmovlps %xmm18, 1016(%r13,%rbx,4)
    \\6261ed00128c9400040000 vmovlpd 1024(%rsp,%rdx,4), %xmm18, %xmm25
    \\62e1fd0813948a09000000 vmovlpd %xmm18, 9(%rdx,%rcx,4)
    \\62616c001608 vmovhps (%rax), %xmm18, %xmm25
    \\62817c0817548c03 vmovhps %xmm18, 24(%r12,%r9,4)
    \\6261ed00164d80 vmovhpd -1024(%rbp), %xmm18, %xmm25
    \\62c1fd0817549d7f vmovhpd %xmm18, 1016(%r13,%rbx,4)
    \\62017d086e4c8c03 vmovd 12(%r12,%r9,4), %xmm25
    \\62e17d087e948a05000000 vmovd %xmm18, 5(%rdx,%rcx,4)
    \\62f1fe087eca {evex} vmovq %xmm2, %xmm1
    \\6281fd08d6548c03 vmovq %xmm18, 24(%r12,%r9,4)
    \\6261fe087e4d80 vmovq -1024(%rbp), %xmm25
    \\62c1fd08d6549d7f vmovq %xmm18, 1016(%r13,%rbx,4)
    \\62657d086eca vmovw %edx, %xmm25
    \\62e57d087e948a03000000 vmovw %xmm18, 3(%rdx,%rcx,4)
    \\62e17c082b10 vmovntps %xmm18, (%rax)
    \\62817c282b548c03 vmovntps %ymm18, 96(%r12,%r9,4)
    \\62e17c482b5580 vmovntps %zmm18, -8192(%rbp)
    \\62c1fd082b549d7f vmovntpd %xmm18, 2032(%r13,%rbx,4)
    \\62e1fd282b949400100000 vmovntpd %ymm18, 4096(%rsp,%rdx,4)
    \\62e1fd482b948a41000000 vmovntpd %zmm18, 65(%rdx,%rcx,4)
    \\62e17d08e710 vmovntdq %xmm18, (%rax)
    \\62817d28e7548c03 vmovntdq %ymm18, 96(%r12,%r9,4)
    \\62e17d48e75580 vmovntdq %zmm18, -8192(%rbp)
    \\62427d082a4c9d7f vmovntdqa 2032(%r13,%rbx,4), %xmm25
    \\62627d282a8c9400100000 vmovntdqa 4096(%rsp,%rdx,4), %ymm25
    \\62627d482a8c8a41000000 vmovntdqa 65(%rdx,%rcx,4), %zmm25
    \\62117c8a5bce vcvtdq2ps %xmm30, %xmm9{%k2}{z}
    \\62617c185b0b vcvtdq2ps (%rbx){1to4}, %xmm25
    \\62117c2e5b4c8c03 vcvtdq2ps 96(%r12,%r9,4), %ymm9{%k6}
    \\62617c385b8b00020000 vcvtdq2ps 512(%rbx){1to8}, %ymm25
    \\62617c585b4b7f vcvtdq2ps 508(%rbx){1to16}, %zmm25
    \\62217c785bca vcvtdq2ps {rz-sae}, %zmm18, %zmm25
    \\62617d085b8c9400080000 vcvtps2dq 2048(%rsp,%rdx,4), %xmm25
    \\62617d185b0b vcvtps2dq (%rbx){1to4}, %xmm25
    \\62f17d285bca {evex} vcvtps2dq %ymm2, %ymm1
    \\62617d385b8b00020000 vcvtps2dq 512(%rbx){1to8}, %ymm25
    \\62617d585b8b00020000 vcvtps2dq 512(%rbx){1to16}, %zmm25
    \\62617d585b0b vcvtps2dq (%rbx){1to16}, %zmm25
    \\62617e185b4b7f vcvttps2dq 508(%rbx){1to4}, %xmm25
    \\62617e185b0b vcvttps2dq (%rbx){1to4}, %xmm25
    \\62617e285b08 vcvttps2dq (%rax), %ymm25
    \\62617e385b8b00020000 vcvttps2dq 512(%rbx){1to8}, %ymm25
    \\62217e485bca vcvttps2dq %zmm18, %zmm25
    \\62217e185bca vcvttps2dq {sae}, %zmm18, %zmm25
    \\62217f0d7aca vcvtudq2ps %xmm18, %xmm25{%k5}
    \\62617f187a0b vcvtudq2ps (%rbx){1to4}, %xmm25
    \\62617f287a8c8a21000000 vcvtudq2ps 33(%rdx,%rcx,4), %ymm25
    \\62617f387a8b00020000 vcvtudq2ps 512(%rbx){1to8}, %ymm25
    \\62217f487aca vcvtudq2ps %zmm18, %zmm25
    \\62617f587a8b00020000 vcvtudq2ps 512(%rbx){1to16}, %zmm25
    \\62417c08794c9d7f vcvtps2udq 2032(%r13,%rbx,4), %xmm25
    \\62617c18790b vcvtps2udq (%rbx){1to4}, %xmm25
    \\62617c38798b00020000 vcvtps2udq 512(%rbx){1to8}, %ymm25
    \\62117c4879ce vcvtps2udq %zmm30, %zmm9
    \\62217c1879ca vcvtps2udq {rn-sae}, %zmm18, %zmm25
    \\62617c18780b vcvttps2udq (%rbx){1to4}, %xmm25
    \\62117caa78ce vcvttps2udq %ymm30, %ymm9{%k2}{z}
    \\62617c38788b00020000 vcvttps2udq 512(%rbx){1to8}, %ymm25
    \\62117cce784c8c03 vcvttps2udq 192(%r12,%r9,4), %zmm9{%k6}{z}
    \\62617c58780b vcvttps2udq (%rbx){1to16}, %zmm25
    \\6211fe08e6ce vcvtqq2pd %xmm30, %xmm9
    \\6261fe18e60b vcvtqq2pd (%rbx){1to2}, %xmm25
    \\6261fe28e68c9400100000 vcvtqq2pd 4096(%rsp,%rdx,4), %ymm25
    \\6261fe38e68b00040000 vcvtqq2pd 1024(%rbx){1to4}, %ymm25
    \\6211fecae6ce vcvtqq2pd %zmm30, %zmm9{%k2}{z}
    \\6221fe58e6ca vcvtqq2pd {ru-sae}, %zmm18, %zmm25
    \\6261fe087a4d80 vcvtuqq2pd -2048(%rbp), %xmm25
    \\6261fe187a0b vcvtuqq2pd (%rbx){1to2}, %xmm25
    \\6261fe387a4b7f vcvtuqq2pd 1016(%rbx){1to4}, %ymm25
    \\6261fe387a8b00040000 vcvtuqq2pd 1024(%rbx){1to4}, %ymm25
    \\6221fe187aca vcvtuqq2pd {rn-sae}, %zmm18, %zmm25
    \\6221fe787aca vcvtuqq2pd {rz-sae}, %zmm18, %zmm25
    \\6211fd8e7b4c8c03 vcvtpd2qq 48(%r12,%r9,4), %xmm9{%k6}{z}
    \\6261fd187b0b vcvtpd2qq (%rbx){1to2}, %xmm25
    \\6221fd2d7bca vcvtpd2qq %ymm18, %ymm25{%k5}
    \\6261fd387b8b00040000 vcvtpd2qq 1024(%rbx){1to4}, %ymm25
    \\6221fd387bca vcvtpd2qq {rd-sae}, %zmm18, %zmm25
    \\6261fd587b0b vcvtpd2qq (%rbx){1to8}, %zmm25
    \\6221fd0879ca vcvtpd2uqq %xmm18, %xmm25
    \\6261fd18790b vcvtpd2uqq (%rbx){1to2}, %xmm25
    \\6241fd28794c9d7f vcvtpd2uqq 4064(%r13,%rbx,4), %ymm25
    \\6261fd38798b00040000 vcvtpd2uqq 1024(%rbx){1to4}, %ymm25
    \\6221fd5879ca vcvtpd2uqq {ru-sae}, %zmm18, %zmm25
    \\6261fd58794b7f vcvtpd2uqq 1016(%rbx){1to8}, %zmm25
    \\6201fd087a4c8c03 vcvttpd2qq 48(%r12,%r9,4), %xmm25
    \\6261fd187a0b vcvttpd2qq (%rbx){1to2}, %xmm25
    \\6261fd387a0b vcvttpd2qq (%rbx){1to4}, %ymm25
    \\6261fd387a8b00040000 vcvttpd2qq 1024(%rbx){1to4}, %ymm25
    \\6261fd587a8b00040000 vcvttpd2qq 1024(%rbx){1to8}, %zmm25
    \\6221fd187aca vcvttpd2qq {sae}, %zmm18, %zmm25
    \\6211fd0e784c8c03 vcvttpd2uqq 48(%r12,%r9,4), %xmm9{%k6}
    \\6261fd18780b vcvttpd2uqq (%rbx){1to2}, %xmm25
    \\6211fd2878ce vcvttpd2uqq %ymm30, %ymm9
    \\6261fd38788b00040000 vcvttpd2uqq 1024(%rbx){1to4}, %ymm25
    \\6221fd4d78ca vcvttpd2uqq %zmm18, %zmm25{%k5}
    \\6261fd58788b00040000 vcvttpd2uqq 1024(%rbx){1to8}, %zmm25
    \\62f57d087dca vcvtph2w %xmm2, %xmm1
    \\62657d187d0b vcvtph2w (%rbx){1to8}, %xmm25
    \\62657d287d4d80 vcvtph2w -4096(%rbp), %ymm25
    \\62657d387d8b00010000 vcvtph2w 256(%rbx){1to16}, %ymm25
    \\62057d487d4c8c03 vcvtph2w 192(%r12,%r9,4), %zmm25
    \\62257d387dca vcvtph2w {rd-sae}, %zmm18, %zmm25
    \\62657c087d08 vcvtph2uw (%rax), %xmm25
    \\62657c187d0b vcvtph2uw (%rbx){1to8}, %xmm25
    \\62157cae7d4c8c03 vcvtph2uw 96(%r12,%r9,4), %ymm9{%k6}{z}
    \\62657c387d8b00010000 vcvtph2uw 256(%rbx){1to16}, %ymm25
    \\62657c487d4d80 vcvtph2uw -8192(%rbp), %zmm25
    \\62257c587dca vcvtph2uw {ru-sae}, %zmm18, %zmm25
    \\62657d087c8c8a11000000 vcvttph2w 17(%rdx,%rcx,4), %xmm25
    \\62657d187c0b vcvttph2w (%rbx){1to8}, %xmm25
    \\62257d287cca vcvttph2w %ymm18, %ymm25
    \\62657d387c8b00010000 vcvttph2w 256(%rbx){1to16}, %ymm25
    \\62657d587c4b7f vcvttph2w 254(%rbx){1to32}, %zmm25
    \\62257d187cca vcvttph2w {sae}, %zmm18, %zmm25
    \\62657c187c8b00010000 vcvttph2uw 256(%rbx){1to8}, %xmm25
    \\62657c187c0b vcvttph2uw (%rbx){1to8}, %xmm25
    \\62057c287c4c8c03 vcvttph2uw 96(%r12,%r9,4), %ymm25
    \\62657c387c8b00010000 vcvttph2uw 256(%rbx){1to16}, %ymm25
    \\62157c487cce vcvttph2uw %zmm30, %zmm9
    \\62657c587c8b00010000 vcvttph2uw 256(%rbx){1to32}, %zmm25
    \\62157e8a7dce vcvtw2ph %xmm30, %xmm9{%k2}{z}
    \\62657e187d0b vcvtw2ph (%rbx){1to8}, %xmm25
    \\62157e2e7d4c8c03 vcvtw2ph 96(%r12,%r9,4), %ymm9{%k6}
    \\62657e387d8b00010000 vcvtw2ph 256(%rbx){1to16}, %ymm25
    \\62657e487d8c8a41000000 vcvtw2ph 65(%rdx,%rcx,4), %zmm25
    \\62657e587d4b7f vcvtw2ph 254(%rbx){1to32}, %zmm25
    \\62657f087d8c9400080000 vcvtuw2ph 2048(%rsp,%rdx,4), %xmm25
    \\62657f187d0b vcvtuw2ph (%rbx){1to8}, %xmm25
    \\62f57f287dca vcvtuw2ph %ymm2, %ymm1
    \\62657f387d8b00010000 vcvtuw2ph 256(%rbx){1to16}, %ymm25
    \\62157f4e7d4c8c03 vcvtuw2ph 192(%r12,%r9,4), %zmm9{%k6}
    \\62657f587d8b00010000 vcvtuw2ph 256(%rbx){1to32}, %zmm25
    \\62617e18e64b7f vcvtdq2pd 508(%rbx){1to2}, %xmm25
    \\62617e18e60b vcvtdq2pd (%rbx){1to2}, %xmm25
    \\62617e28e608 vcvtdq2pd (%rax), %ymm25
    \\62617e38e68b00020000 vcvtdq2pd 512(%rbx){1to4}, %ymm25
    \\62117ecee64c8c03 vcvtdq2pd 96(%r12,%r9,4), %zmm9{%k6}{z}
    \\62617e58e64b7f vcvtdq2pd 508(%rbx){1to8}, %zmm25
    \\62217e0d7aca vcvtudq2pd %xmm18, %xmm25{%k5}
    \\62617e187a0b vcvtudq2pd (%rbx){1to2}, %xmm25
    \\62617e287a8c8a11000000 vcvtudq2pd 17(%rdx,%rcx,4), %ymm25
    \\62617e387a8b00020000 vcvtudq2pd 512(%rbx){1to4}, %ymm25
    \\62217e487aca vcvtudq2pd %ymm18, %zmm25
    \\62617e587a4b7f vcvtudq2pd 508(%rbx){1to8}, %zmm25
    \\62417c085a4c9d7f vcvtps2pd 1016(%r13,%rbx,4), %xmm25
    \\62617c185a0b vcvtps2pd (%rbx){1to2}, %xmm25
    \\62617c385a8b00020000 vcvtps2pd 512(%rbx){1to4}, %ymm25
    \\62217c185aca vcvtps2pd {sae}, %ymm18, %zmm25
    \\62617c585a4b7f vcvtps2pd 508(%rbx){1to8}, %zmm25
    \\62617d187b0b vcvtps2qq (%rbx){1to2}, %xmm25
    \\62117daa7bce vcvtps2qq %xmm30, %ymm9{%k2}{z}
    \\62617d387b8b00020000 vcvtps2qq 512(%rbx){1to4}, %ymm25
    \\62617d587b8b00020000 vcvtps2qq 512(%rbx){1to8}, %zmm25
    \\62217d787bca vcvtps2qq {rz-sae}, %ymm18, %zmm25
    \\62117d0879ce vcvtps2uqq %xmm30, %xmm9
    \\62617d18790b vcvtps2uqq (%rbx){1to2}, %xmm25
    \\62617d28798c9400080000 vcvtps2uqq 2048(%rsp,%rdx,4), %ymm25
    \\62617d38798b00020000 vcvtps2uqq 512(%rbx){1to4}, %ymm25
    \\62f17d4879ca vcvtps2uqq %ymm2, %zmm1
    \\62617d58790b vcvtps2uqq (%rbx){1to8}, %zmm25
    \\62617d087a4d80 vcvttps2qq -1024(%rbp), %xmm25
    \\62617d187a0b vcvttps2qq (%rbx){1to2}, %xmm25
    \\62617d387a4b7f vcvttps2qq 508(%rbx){1to4}, %ymm25
    \\62617d387a8b00020000 vcvttps2qq 512(%rbx){1to4}, %ymm25
    \\62f17d487aca vcvttps2qq %ymm2, %zmm1
    \\62617d587a8b00020000 vcvttps2qq 512(%rbx){1to8}, %zmm25
    \\62117d8e784c8c03 vcvttps2uqq 24(%r12,%r9,4), %xmm9{%k6}{z}
    \\62617d18780b vcvttps2uqq (%rbx){1to2}, %xmm25
    \\62217d2d78ca vcvttps2uqq %xmm18, %ymm25{%k5}
    \\62617d38788b00020000 vcvttps2uqq 512(%rbx){1to4}, %ymm25
    \\62117dca78ce vcvttps2uqq %ymm30, %zmm9{%k2}{z}
    \\62617d58784b7f vcvttps2uqq 508(%rbx){1to8}, %zmm25
    \\62227d0813ca vcvtph2ps %xmm18, %xmm25
    \\62427d28134c9d7f vcvtph2ps 2032(%r13,%rbx,4), %ymm25
    \\62027d48134c8c03 vcvtph2ps 96(%r12,%r9,4), %zmm25
    \\62227d1813ca vcvtph2ps {sae}, %ymm18, %zmm25
    \\62067d08134c8c03 vcvtph2psx 24(%r12,%r9,4), %xmm25
    \\62667d18130b vcvtph2psx (%rbx){1to4}, %xmm25
    \\62667d38130b vcvtph2psx (%rbx){1to8}, %ymm25
    \\62667d38138b00010000 vcvtph2psx 256(%rbx){1to8}, %ymm25
    \\62167d4e134c8c03 vcvtph2psx 96(%r12,%r9,4), %zmm9{%k6}
    \\62267d1813ca vcvtph2psx {sae}, %ymm18, %zmm25
    \\62157d0e5b4c8c03 vcvtph2dq 24(%r12,%r9,4), %xmm9{%k6}
    \\62657d185b0b vcvtph2dq (%rbx){1to4}, %xmm25
    \\62157d285bce vcvtph2dq %xmm30, %ymm9
    \\62657d385b8b00010000 vcvtph2dq 256(%rbx){1to8}, %ymm25
    \\62257d185bca vcvtph2dq {rn-sae}, %ymm18, %zmm25
    \\62257d585bca vcvtph2dq {ru-sae}, %ymm18, %zmm25
    \\62f57e085bca vcvttph2dq %xmm2, %xmm1
    \\62657e185b0b vcvttph2dq (%rbx){1to4}, %xmm25
    \\62657e285b4d80 vcvttph2dq -2048(%rbp), %ymm25
    \\62657e385b8b00010000 vcvttph2dq 256(%rbx){1to8}, %ymm25
    \\62257e4d5bca vcvttph2dq %ymm18, %zmm25{%k5}
    \\62657e585b4b7f vcvttph2dq 254(%rbx){1to16}, %zmm25
    \\62657c087908 vcvtph2udq (%rax), %xmm25
    \\62657c18790b vcvtph2udq (%rbx){1to4}, %xmm25
    \\62157cae794c8c03 vcvtph2udq 48(%r12,%r9,4), %ymm9{%k6}{z}
    \\62657c38798b00010000 vcvtph2udq 256(%rbx){1to8}, %ymm25
    \\62257c5879ca vcvtph2udq {ru-sae}, %ymm18, %zmm25
    \\62657c58790b vcvtph2udq (%rbx){1to16}, %zmm25
    \\62657c08788c8a09000000 vcvttph2udq 9(%rdx,%rcx,4), %xmm25
    \\62657c18780b vcvttph2udq (%rbx){1to4}, %xmm25
    \\62257c2878ca vcvttph2udq %xmm18, %ymm25
    \\62657c38788b00010000 vcvttph2udq 256(%rbx){1to8}, %ymm25
    \\62657c48788c8a21000000 vcvttph2udq 33(%rdx,%rcx,4), %zmm25
    \\62257c1878ca vcvttph2udq {sae}, %ymm18, %zmm25
    \\6261ff18e68b00040000 vcvtpd2dq 1024(%rbx){1to2}, %xmm25
    \\6261ff18e60b vcvtpd2dq (%rbx){1to2}, %xmm25
    \\6201ff28e64c8c03 vcvtpd2dqy 96(%r12,%r9,4), %xmm25
    \\6261ff38e68b00040000 vcvtpd2dq 1024(%rbx){1to4}, %xmm25
    \\6261ff48e608 vcvtpd2dq (%rax), %ymm25
    \\6261ff58e68b00040000 vcvtpd2dq 1024(%rbx){1to8}, %ymm25
    \\6211fd8ae6ce vcvttpd2dq %xmm30, %xmm9{%k2}{z}
    \\6261fd18e60b vcvttpd2dq (%rbx){1to2}, %xmm25
    \\6211fd2ee64c8c03 vcvttpd2dqy 96(%r12,%r9,4), %xmm9{%k6}
    \\6261fd38e68b00040000 vcvttpd2dq 1024(%rbx){1to4}, %xmm25
    \\6211fd48e6ce vcvttpd2dq %zmm30, %ymm9
    \\6261fd58e64b7f vcvttpd2dq 1016(%rbx){1to8}, %ymm25
    \\6261fd085a8c9400080000 vcvtpd2psx 2048(%rsp,%rdx,4), %xmm25
    \\6261fd185a0b vcvtpd2ps (%rbx){1to2}, %xmm25
    \\62f1fd285aca {evex} vcvtpd2ps %ymm2, %xmm1
    \\6261fd385a8b00040000 vcvtpd2ps 1024(%rbx){1to4}, %xmm25
    \\6261fd485a4d80 vcvtpd2ps -8192(%rbp), %ymm25
    \\6221fd385aca vcvtpd2ps {rd-sae}, %zmm18, %ymm25
    \\6261fc18794b7f vcvtpd2udq 1016(%rbx){1to2}, %xmm25
    \\6261fc18790b vcvtpd2udq (%rbx){1to2}, %xmm25
    \\6261fc287908 vcvtpd2udqy (%rax), %xmm25
    \\6261fc38798b00040000 vcvtpd2udq 1024(%rbx){1to4}, %xmm25
    \\6241fc48794c9d7f vcvtpd2udq 8128(%r13,%rbx,4), %ymm25
    \\6221fc5879ca vcvtpd2udq {ru-sae}, %zmm18, %ymm25
    \\6221fc0d78ca vcvttpd2udq %xmm18, %xmm25{%k5}
    \\6261fc18780b vcvttpd2udq (%rbx){1to2}, %xmm25
    \\6261fc28788c8a21000000 vcvttpd2udqy 33(%rdx,%rcx,4), %xmm25
    \\6261fc38788b00040000 vcvttpd2udq 1024(%rbx){1to4}, %xmm25
    \\6261fc58780b vcvttpd2udq (%rbx){1to8}, %ymm25
    \\6261fc58788b00040000 vcvttpd2udq 1024(%rbx){1to8}, %ymm25
    \\6241fc085b4c9d7f vcvtqq2psx 2032(%r13,%rbx,4), %xmm25
    \\6261fc185b0b vcvtqq2ps (%rbx){1to2}, %xmm25
    \\6261fc385b8b00040000 vcvtqq2ps 1024(%rbx){1to4}, %xmm25
    \\6261fc485b8c8a41000000 vcvtqq2ps 65(%rdx,%rcx,4), %ymm25
    \\6261fc585b0b vcvtqq2ps (%rbx){1to8}, %ymm25
    \\6261ff187a0b vcvtuqq2ps (%rbx){1to2}, %xmm25
    \\6211ffaa7ace vcvtuqq2ps %ymm30, %xmm9{%k2}{z}
    \\6261ff387a8b00040000 vcvtuqq2ps 1024(%rbx){1to4}, %xmm25
    \\6211ff4e7a4c8c03 vcvtuqq2ps 192(%r12,%r9,4), %ymm9{%k6}
    \\6261ff587a4b7f vcvtuqq2ps 1016(%rbx){1to8}, %ymm25
    \\62157d081dce vcvtps2phx %xmm30, %xmm9
    \\62657d181d0b vcvtps2phx (%rbx){1to4}, %xmm25
    \\62657d281d8c9400100000 vcvtps2phxy 4096(%rsp,%rdx,4), %xmm25
    \\62657d381d8b00020000 vcvtps2phx 512(%rbx){1to8}, %xmm25
    \\62157dce1d4c8c03 vcvtps2phx 192(%r12,%r9,4), %ymm9{%k6}{z}
    \\62657d581d8b00020000 vcvtps2phx 512(%rbx){1to16}, %ymm25
    \\62657c085b4d80 vcvtdq2phx -2048(%rbp), %xmm25
    \\62657c185b0b vcvtdq2ph (%rbx){1to4}, %xmm25
    \\62657c385b4b7f vcvtdq2ph 508(%rbx){1to8}, %xmm25
    \\62657c385b8b00020000 vcvtdq2ph 512(%rbx){1to8}, %xmm25
    \\62657c585b0b vcvtdq2ph (%rbx){1to16}, %ymm25
    \\62257c185bca vcvtdq2ph {rn-sae}, %zmm18, %ymm25
    \\62157f8e7a4c8c03 vcvtudq2phx 48(%r12,%r9,4), %xmm9{%k6}{z}
    \\62657f187a0b vcvtudq2ph (%rbx){1to4}, %xmm25
    \\62257f2d7aca vcvtudq2ph %ymm18, %xmm25{%k5}
    \\62657f387a8b00020000 vcvtudq2ph 512(%rbx){1to8}, %xmm25
    \\62657f587a4b7f vcvtudq2ph 508(%rbx){1to16}, %ymm25
    \\62257f387aca vcvtudq2ph {rd-sae}, %zmm18, %ymm25
    \\62227e0872ca vcvtneps2bf16 %xmm18, %xmm25
    \\62627e18720b vcvtneps2bf16 (%rbx){1to4}, %xmm25
    \\62427e28724c9d7f vcvtneps2bf16y 4064(%r13,%rbx,4), %xmm25
    \\62627e38728b00020000 vcvtneps2bf16 512(%rbx){1to8}, %xmm25
    \\62627e58728b00020000 vcvtneps2bf16 512(%rbx){1to16}, %ymm25
    \\62627e58724b7f vcvtneps2bf16 508(%rbx){1to16}, %ymm25
    \\62057c085a4c8c03 vcvtph2pd 12(%r12,%r9,4), %xmm25
    \\62657c185a0b vcvtph2pd (%rbx){1to2}, %xmm25
    \\62657c385a0b vcvtph2pd (%rbx){1to4}, %ymm25
    \\62657c385a8b00010000 vcvtph2pd 256(%rbx){1to4}, %ymm25
    \\62657c485a4d80 vcvtph2pd -2048(%rbp), %zmm25
    \\62257c185aca vcvtph2pd {sae}, %xmm18, %zmm25
    \\62157d0e7b4c8c03 vcvtph2qq 12(%r12,%r9,4), %xmm9{%k6}
    \\62657d187b0b vcvtph2qq (%rbx){1to2}, %xmm25
    \\62157d287bce vcvtph2qq %xmm30, %ymm9
    \\62657d387b8b00010000 vcvtph2qq 256(%rbx){1to4}, %ymm25
    \\62257d487bca vcvtph2qq %xmm18, %zmm25
    \\62657d587b0b vcvtph2qq (%rbx){1to8}, %zmm25
    \\62f57d0879ca vcvtph2uqq %xmm2, %xmm1
    \\62657d18790b vcvtph2uqq (%rbx){1to2}, %xmm25
    \\62657d28794d80 vcvtph2uqq -1024(%rbp), %ymm25
    \\62657d38798b00010000 vcvtph2uqq 256(%rbx){1to4}, %ymm25
    \\62157d4879ce vcvtph2uqq %xmm30, %zmm9
    \\62657d58794b7f vcvtph2uqq 254(%rbx){1to8}, %zmm25
    \\62657d087a08 vcvttph2qq (%rax), %xmm25
    \\62657d187a0b vcvttph2qq (%rbx){1to2}, %xmm25
    \\62157dae7a4c8c03 vcvttph2qq 24(%r12,%r9,4), %ymm9{%k6}{z}
    \\62657d387a8b00010000 vcvttph2qq 256(%rbx){1to4}, %ymm25
    \\62257d4d7aca vcvttph2qq %xmm18, %zmm25{%k5}
    \\62657d587a0b vcvttph2qq (%rbx){1to8}, %zmm25
    \\62657d08788c8a05000000 vcvttph2uqq 5(%rdx,%rcx,4), %xmm25
    \\62657d18780b vcvttph2uqq (%rbx){1to2}, %xmm25
    \\62257d2878ca vcvttph2uqq %xmm18, %ymm25
    \\62657d38788b00010000 vcvttph2uqq 256(%rbx){1to4}, %ymm25
    \\62057d48784c8c03 vcvttph2uqq 48(%r12,%r9,4), %zmm25
    \\62257d1878ca vcvttph2uqq {sae}, %xmm18, %zmm25
    \\6265fd185a8b00040000 vcvtpd2ph 1024(%rbx){1to2}, %xmm25
    \\6265fd185a0b vcvtpd2ph (%rbx){1to2}, %xmm25
    \\6205fd285a4c8c03 vcvtpd2phy 96(%r12,%r9,4), %xmm25
    \\6265fd385a8b00040000 vcvtpd2ph 1024(%rbx){1to4}, %xmm25
    \\6225fd185aca vcvtpd2ph {rn-sae}, %zmm18, %xmm25
    \\6225fd385aca vcvtpd2ph {rd-sae}, %zmm18, %xmm25
    \\6215fc8a5bce vcvtqq2ph %xmm30, %xmm9{%k2}{z}
    \\6265fc185b0b vcvtqq2ph (%rbx){1to2}, %xmm25
    \\6215fc2e5b4c8c03 vcvtqq2phy 96(%r12,%r9,4), %xmm9{%k6}
    \\6265fc385b8b00040000 vcvtqq2ph 1024(%rbx){1to4}, %xmm25
    \\6225fc385bca vcvtqq2ph {rd-sae}, %zmm18, %xmm25
    \\6225fc585bca vcvtqq2ph {ru-sae}, %zmm18, %xmm25
    \\6265ff087a8c9400080000 vcvtuqq2phx 2048(%rsp,%rdx,4), %xmm25
    \\6265ff187a0b vcvtuqq2ph (%rbx){1to2}, %xmm25
    \\62f5ff287aca vcvtuqq2ph %ymm2, %xmm1
    \\6265ff387a8b00040000 vcvtuqq2ph 1024(%rbx){1to4}, %xmm25
    \\6225ff587aca vcvtuqq2ph {ru-sae}, %zmm18, %xmm25
    \\6225ff787aca vcvtuqq2ph {rz-sae}, %zmm18, %xmm25
    \\62837d081d548c0307 vcvtps2ph $7, %xmm18, 24(%r12,%r9,4)
    \\62837d281dd105 vcvtps2ph $5, %ymm18, %xmm25
    \\62837d481d548c0307 vcvtps2ph $7, %zmm18, 96(%r12,%r9,4)
    \\62837d181dd101 vcvtps2ph $1, {sae}, %zmm18, %ymm25
    \\62426f0572cc vcvtne2ps2bf16 %xmm12, %xmm18, %xmm25{%k5}
    \\62626f10720b vcvtne2ps2bf16 (%rbx){1to4}, %xmm18, %xmm25
    \\62626f20728c8a21000000 vcvtne2ps2bf16 33(%rdx,%rcx,4), %ymm18, %ymm25
    \\62626f30728b00020000 vcvtne2ps2bf16 512(%rbx){1to8}, %ymm18, %ymm25
    \\62426f4072cc vcvtne2ps2bf16 %zmm12, %zmm18, %zmm25
    \\62626f50724b7f vcvtne2ps2bf16 508(%rbx){1to16}, %zmm18, %zmm25
    \\62426e00524c9d7f vdpbf16ps 2032(%r13,%rbx,4), %xmm18, %xmm25
    \\62626e10520b vdpbf16ps (%rbx){1to4}, %xmm18, %xmm25
    \\62626e30528b00020000 vdpbf16ps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62026e40524c8c03 vdpbf16ps 192(%r12,%r9,4), %zmm18, %zmm25
    \\62626e50524b7f vdpbf16ps 508(%rbx){1to16}, %zmm18, %zmm25
    \\62016e005a4c8c03 vcvtss2sd 12(%r12,%r9,4), %xmm18, %xmm25
    \\62416e105acc vcvtss2sd {sae}, %xmm12, %xmm18, %xmm25
    \\6261ef005a4d80 vcvtsd2ss -1024(%rbp), %xmm18, %xmm25
    \\6241ef105acc vcvtsd2ss {rn-sae}, %xmm12, %xmm18, %xmm25
    \\62066c00134c8c03 vcvtsh2ss 6(%r12,%r9,4), %xmm18, %xmm25
    \\62466c1013cc vcvtsh2ss {sae}, %xmm12, %xmm18, %xmm25
    \\62456c701dcc vcvtss2sh {rz-sae}, %xmm12, %xmm18, %xmm25
    \\62456c501dcc vcvtss2sh {ru-sae}, %xmm12, %xmm18, %xmm25
    \\62158f065a4c8c03 vcvtsd2sh 24(%r12,%r9,4), %xmm30, %xmm9{%k6}
    \\6245ef705acc vcvtsd2sh {rz-sae}, %xmm12, %xmm18, %xmm25
    \\62f56e085acb vcvtsh2sd %xmm3, %xmm2, %xmm1
    \\62456e105acc vcvtsh2sd {sae}, %xmm12, %xmm18, %xmm25
    \\62616e002a08 vcvtsi2ssl (%rax), %xmm18, %xmm25
    \\62616e302acc vcvtsi2ss %esp, {rd-sae}, %xmm18, %xmm25
    \\62616e007bcc vcvtusi2ss %esp, %xmm18, %xmm25
    \\62616e507bcc vcvtusi2ss %esp, {ru-sae}, %xmm18, %xmm25
    \\62917e082d4c8c03 {evex} vcvtss2si 12(%r12,%r9,4), %ecx
    \\62b17e782dca vcvtss2si {rz-sae}, %xmm18, %ecx
    \\62f17e082cca {evex} vcvttss2si %xmm2, %ecx
    \\62b17e182cca vcvttss2si {sae}, %xmm18, %ecx
    \\62f17e08794d80 vcvtss2usi -512(%rbp), %ecx
    \\62b17e3879ca vcvtss2usi {rd-sae}, %xmm18, %ecx
    \\62f17e087808 vcvttss2usi (%rax), %ecx
    \\62b17e1878ca vcvttss2usi {sae}, %xmm18, %ecx
    \\6241ee002a4c9d7f vcvtsi2ssq 1016(%r13,%rbx,4), %xmm18, %xmm25
    \\6261ee702acc vcvtsi2ss %rsp, {rz-sae}, %xmm18, %xmm25
    \\6261ee307bcc vcvtusi2ss %rsp, {rd-sae}, %xmm18, %xmm25
    \\6261ee107bcc vcvtusi2ss %rsp, {rn-sae}, %xmm18, %xmm25
    \\62f1fe082d8c9400020000 {evex} vcvtss2si 512(%rsp,%rdx,4), %rcx
    \\62b1fe382dca vcvtss2si {rd-sae}, %xmm18, %rcx
    \\6291fe082cce vcvttss2si %xmm30, %rcx
    \\62b1fe182cca vcvttss2si {sae}, %xmm18, %rcx
    \\62f1fe08798c8a05000000 vcvtss2usi 5(%rdx,%rcx,4), %rcx
    \\62b1fe7879ca vcvtss2usi {rz-sae}, %xmm18, %rcx
    \\62f1fe08784d80 vcvttss2usi -512(%rbp), %rcx
    \\62b1fe1878ca vcvttss2usi {sae}, %xmm18, %rcx
    \\62416f002a4c9d7f vcvtsi2sdl 508(%r13,%rbx,4), %xmm18, %xmm25
    \\62016f007b4c8c03 vcvtusi2sdl 12(%r12,%r9,4), %xmm18, %xmm25
    \\62b17f082dca vcvtsd2si %xmm18, %ecx
    \\62b17f782dca vcvtsd2si {rz-sae}, %xmm18, %ecx
    \\62f17f082c08 {evex} vcvttsd2si (%rax), %ecx
    \\62b17f182cca vcvttsd2si {sae}, %xmm18, %ecx
    \\62917f0879ce vcvtsd2usi %xmm30, %ecx
    \\62b17f3879ca vcvtsd2usi {rd-sae}, %xmm18, %ecx
    \\62f17f08788c9400040000 vcvttsd2usi 1024(%rsp,%rdx,4), %ecx
    \\62b17f1878ca vcvttsd2usi {sae}, %xmm18, %ecx
    \\6261ef102acc vcvtsi2sd %rsp, {rn-sae}, %xmm18, %xmm25
    \\6261ef702acc vcvtsi2sd %rsp, {rz-sae}, %xmm18, %xmm25
    \\6241ef007b4c9d7f vcvtusi2sdq 1016(%r13,%rbx,4), %xmm18, %xmm25
    \\6261ef107bcc vcvtusi2sd %rsp, {rn-sae}, %xmm18, %xmm25
    \\62b1ff382dca vcvtsd2si {rd-sae}, %xmm18, %rcx
    \\62f1ff082c4d80 {evex} vcvttsd2si -1024(%rbp), %rcx
    \\62b1ff182cca vcvttsd2si {sae}, %xmm18, %rcx
    \\62b1ff5879ca vcvtsd2usi {ru-sae}, %xmm18, %rcx
    \\62b1ff7879ca vcvtsd2usi {rz-sae}, %xmm18, %rcx
    \\62f1ff0878ca vcvttsd2usi %xmm2, %rcx
    \\62b1ff1878ca vcvttsd2usi {sae}, %xmm18, %rcx
    \\62656e702acc vcvtsi2sh %esp, {rz-sae}, %xmm18, %xmm25
    \\62656e302acc vcvtsi2sh %esp, {rd-sae}, %xmm18, %xmm25
    \\62f56e087bcb vcvtusi2sh %ebx, %xmm2, %xmm1
    \\62656e507bcc vcvtusi2sh %esp, {ru-sae}, %xmm18, %xmm25
    \\62f57e082d08 vcvtsh2si (%rax), %ecx
    \\62b57e782dca vcvtsh2si {rz-sae}, %xmm18, %ecx
    \\62f57e082c8c9400010000 vcvttsh2si 256(%rsp,%rdx,4), %ecx
    \\62b57e182cca vcvttsh2si {sae}, %xmm18, %ecx
    \\62957e08794c8c03 vcvtsh2usi 6(%r12,%r9,4), %ecx
    \\62b57e3879ca vcvtsh2usi {rd-sae}, %xmm18, %ecx
    \\62957e0878ce vcvttsh2usi %xmm30, %ecx
    \\62b57e1878ca vcvttsh2usi {sae}, %xmm18, %ecx
    \\6265ee002a4d80 vcvtsi2shq -1024(%rbp), %xmm18, %xmm25
    \\6265ee702acc vcvtsi2sh %rsp, {rz-sae}, %xmm18, %xmm25
    \\6265ee107bcc vcvtusi2sh %rsp, {rn-sae}, %xmm18, %xmm25
    \\62d5fe082d4c9d7f vcvtsh2si 254(%r13,%rbx,4), %rcx
    \\62b5fe382dca vcvtsh2si {rd-sae}, %xmm18, %rcx
    \\62f5fe082cca vcvttsh2si %xmm2, %rcx
    \\62b5fe182cca vcvttsh2si {sae}, %xmm18, %rcx
    \\62f5fe08798c9400010000 vcvtsh2usi 256(%rsp,%rdx,4), %rcx
    \\62b5fe7879ca vcvtsh2usi {rz-sae}, %xmm18, %rcx
    \\62f5fe087808 vcvttsh2usi (%rax), %rcx
    \\62b5fe1878ca vcvttsh2usi {sae}, %xmm18, %rcx
    \\62426d0596cc vfmaddsub132ps %xmm12, %xmm18, %xmm25{%k5}
    \\62626d10960b vfmaddsub132ps (%rbx){1to4}, %xmm18, %xmm25
    \\62626d20968c8a21000000 vfmaddsub132ps 33(%rdx,%rcx,4), %ymm18, %ymm25
    \\62626d30968b00020000 vfmaddsub132ps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62426d1096cc vfmaddsub132ps {rn-sae}, %zmm12, %zmm18, %zmm25
    \\6242ed00964c9d7f vfmaddsub132pd 2032(%r13,%rbx,4), %xmm18, %xmm25
    \\6262ed10960b vfmaddsub132pd (%rbx){1to2}, %xmm18, %xmm25
    \\6262ed30968b00040000 vfmaddsub132pd 1024(%rbx){1to4}, %ymm18, %ymm25
    \\6242ed3096cc vfmaddsub132pd {rd-sae}, %zmm12, %zmm18, %zmm25
    \\62666d10960b vfmaddsub132ph (%rbx){1to8}, %xmm18, %xmm25
    \\62360da296cf vfmaddsub132ph %ymm23, %ymm30, %ymm9{%k2}{z}
    \\62666d30968b00010000 vfmaddsub132ph 256(%rbx){1to16}, %ymm18, %ymm25
    \\62466d5096cc vfmaddsub132ph {ru-sae}, %zmm12, %zmm18, %zmm25
    \\62320d0097cf vfmsubadd132ps %xmm23, %xmm30, %xmm9
    \\62626d10970b vfmsubadd132ps (%rbx){1to4}, %xmm18, %xmm25
    \\62626d20978c9400100000 vfmsubadd132ps 4096(%rsp,%rdx,4), %ymm18, %ymm25
    \\62626d30978b00020000 vfmsubadd132ps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62426d7097cc vfmsubadd132ps {rz-sae}, %zmm12, %zmm18, %zmm25
    \\6262ed00974d80 vfmsubadd132pd -2048(%rbp), %xmm18, %xmm25
    \\6262ed10970b vfmsubadd132pd (%rbx){1to2}, %xmm18, %xmm25
    \\6262ed30974b7f vfmsubadd132pd 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6262ed30978b00040000 vfmsubadd132pd 1024(%rbx){1to4}, %ymm18, %ymm25
    \\6262ed409708 vfmsubadd132pd (%rax), %zmm18, %zmm25
    \\6262ed50970b vfmsubadd132pd (%rbx){1to8}, %zmm18, %zmm25
    \\62160d86974c8c03 vfmsubadd132ph 48(%r12,%r9,4), %xmm30, %xmm9{%k6}{z}
    \\62666d10970b vfmsubadd132ph (%rbx){1to8}, %xmm18, %xmm25
    \\62466d2597cc vfmsubadd132ph %ymm12, %ymm18, %ymm25{%k5}
    \\62666d30978b00010000 vfmsubadd132ph 256(%rbx){1to16}, %ymm18, %ymm25
    \\62066d40974c8c03 vfmsubadd132ph 192(%r12,%r9,4), %zmm18, %zmm25
    \\62666d50974b7f vfmsubadd132ph 254(%rbx){1to32}, %zmm18, %zmm25
    \\62426d0098cc vfmadd132ps %xmm12, %xmm18, %xmm25
    \\62626d10980b vfmadd132ps (%rbx){1to4}, %xmm18, %xmm25
    \\62426d20984c9d7f vfmadd132ps 4064(%r13,%rbx,4), %ymm18, %ymm25
    \\62626d30988b00020000 vfmadd132ps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62626d40984d80 vfmadd132ps -8192(%rbp), %zmm18, %zmm25
    \\62626d50988b00020000 vfmadd132ps 512(%rbx){1to16}, %zmm18, %zmm25
    \\62426d0599cc vfmadd132ss %xmm12, %xmm18, %xmm25{%k5}
    \\62426d5099cc vfmadd132ss {ru-sae}, %xmm12, %xmm18, %xmm25
    \\6262ed10980b vfmadd132pd (%rbx){1to2}, %xmm18, %xmm25
    \\6262ed10988b00040000 vfmadd132pd 1024(%rbx){1to2}, %xmm18, %xmm25
    \\62328da298cf vfmadd132pd %ymm23, %ymm30, %ymm9{%k2}{z}
    \\6262ed30984b7f vfmadd132pd 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6262ed50988b00040000 vfmadd132pd 1024(%rbx){1to8}, %zmm18, %zmm25
    \\6262ed50984b7f vfmadd132pd 1016(%rbx){1to8}, %zmm18, %zmm25
    \\6262ed00998c8a09000000 vfmadd132sd 9(%rdx,%rcx,4), %xmm18, %xmm25
    \\6242ed5099cc vfmadd132sd {ru-sae}, %xmm12, %xmm18, %xmm25
    \\62666d00988c9400080000 vfmadd132ph 2048(%rsp,%rdx,4), %xmm18, %xmm25
    \\62666d10984b7f vfmadd132ph 254(%rbx){1to8}, %xmm18, %xmm25
    \\62f66d2898cb vfmadd132ph %ymm3, %ymm2, %ymm1
    \\62666d30980b vfmadd132ph (%rbx){1to16}, %ymm18, %ymm25
    \\62466d5098cc vfmadd132ph {ru-sae}, %zmm12, %zmm18, %zmm25
    \\62666d50980b vfmadd132ph (%rbx){1to32}, %zmm18, %zmm25
    \\62466d7099cc vfmadd132sh {rz-sae}, %xmm12, %xmm18, %xmm25
    \\62466d5099cc vfmadd132sh {ru-sae}, %xmm12, %xmm18, %xmm25
    \\62626d009a08 vfmsub132ps (%rax), %xmm18, %xmm25
    \\62626d109a0b vfmsub132ps (%rbx){1to4}, %xmm18, %xmm25
    \\62120da69a4c8c03 vfmsub132ps 96(%r12,%r9,4), %ymm30, %ymm9{%k6}{z}
    \\62626d309a8b00020000 vfmsub132ps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62120d469a4c8c03 vfmsub132ps 192(%r12,%r9,4), %zmm30, %zmm9{%k6}
    \\62426d709acc vfmsub132ps {rz-sae}, %zmm12, %zmm18, %zmm25
    \\62320d009bcf vfmsub132ss %xmm23, %xmm30, %xmm9
    \\62426d509bcc vfmsub132ss {ru-sae}, %xmm12, %xmm18, %xmm25
    \\6242ed009acc vfmsub132pd %xmm12, %xmm18, %xmm25
    \\6262ed109a8b00040000 vfmsub132pd 1024(%rbx){1to2}, %xmm18, %xmm25
    \\6242ed209a4c9d7f vfmsub132pd 4064(%r13,%rbx,4), %ymm18, %ymm25
    \\6262ed309a4b7f vfmsub132pd 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6242ed459acc vfmsub132pd %zmm12, %zmm18, %zmm25{%k5}
    \\6242ed509acc vfmsub132pd {ru-sae}, %zmm12, %zmm18, %zmm25
    \\6262ed009b8c9400040000 vfmsub132sd 1024(%rsp,%rdx,4), %xmm18, %xmm25
    \\6242ed509bcc vfmsub132sd {ru-sae}, %xmm12, %xmm18, %xmm25
    \\62666d109a0b vfmsub132ph (%rbx){1to8}, %xmm18, %xmm25
    \\62666d109a4b7f vfmsub132ph 254(%rbx){1to8}, %xmm18, %xmm25
    \\62360da29acf vfmsub132ph %ymm23, %ymm30, %ymm9{%k2}{z}
    \\62666d309a0b vfmsub132ph (%rbx){1to16}, %ymm18, %ymm25
    \\62666d409a4d80 vfmsub132ph -8192(%rbp), %zmm18, %zmm25
    \\62466d309acc vfmsub132ph {rd-sae}, %zmm12, %zmm18, %zmm25
    \\62466d509bcc vfmsub132sh {ru-sae}, %xmm12, %xmm18, %xmm25
    \\62626d009c8c9400080000 vfnmadd132ps 2048(%rsp,%rdx,4), %xmm18, %xmm25
    \\62626d109c0b vfnmadd132ps (%rbx){1to4}, %xmm18, %xmm25
    \\62f26d289ccb {evex} vfnmadd132ps %ymm3, %ymm2, %ymm1
    \\62626d309c8b00020000 vfnmadd132ps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62626d509c8b00020000 vfnmadd132ps 512(%rbx){1to16}, %zmm18, %zmm25
    \\62426d109ccc vfnmadd132ps {rn-sae}, %zmm12, %zmm18, %zmm25
    \\62426d009dcc vfnmadd132ss %xmm12, %xmm18, %xmm25
    \\62426d509dcc vfnmadd132ss {ru-sae}, %xmm12, %xmm18, %xmm25
    \\6262ed009c08 vfnmadd132pd (%rax), %xmm18, %xmm25
    \\6262ed109c8b00040000 vfnmadd132pd 1024(%rbx){1to2}, %xmm18, %xmm25
    \\62128da69c4c8c03 vfnmadd132pd 96(%r12,%r9,4), %ymm30, %ymm9{%k6}{z}
    \\6262ed309c4b7f vfnmadd132pd 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6242ed509ccc vfnmadd132pd {ru-sae}, %zmm12, %zmm18, %zmm25
    \\6262ed509c8b00040000 vfnmadd132pd 1024(%rbx){1to8}, %zmm18, %zmm25
    \\6242ed009d4c9d7f vfnmadd132sd 1016(%r13,%rbx,4), %xmm18, %xmm25
    \\6242ed509dcc vfnmadd132sd {ru-sae}, %xmm12, %xmm18, %xmm25
    \\62466d009ccc vfnmadd132ph %xmm12, %xmm18, %xmm25
    \\62666d109c4b7f vfnmadd132ph 254(%rbx){1to8}, %xmm18, %xmm25
    \\62466d209c4c9d7f vfnmadd132ph 4064(%r13,%rbx,4), %ymm18, %ymm25
    \\62666d309c0b vfnmadd132ph (%rbx){1to16}, %ymm18, %ymm25
    \\62160d469c4c8c03 vfnmadd132ph 192(%r12,%r9,4), %zmm30, %zmm9{%k6}
    \\62666d509c4b7f vfnmadd132ph 254(%rbx){1to32}, %zmm18, %zmm25
    \\62466d309dcc vfnmadd132sh {rd-sae}, %xmm12, %xmm18, %xmm25
    \\62466d509dcc vfnmadd132sh {ru-sae}, %xmm12, %xmm18, %xmm25
    \\62626d109e0b vfnmsub132ps (%rbx){1to4}, %xmm18, %xmm25
    \\62320da29ecf vfnmsub132ps %ymm23, %ymm30, %ymm9{%k2}{z}
    \\62626d309e8b00020000 vfnmsub132ps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62426d459ecc vfnmsub132ps %zmm12, %zmm18, %zmm25{%k5}
    \\62626d509e0b vfnmsub132ps (%rbx){1to16}, %zmm18, %zmm25
    \\62f26d089fcb {evex} vfnmsub132ss %xmm3, %xmm2, %xmm1
    \\62426d509fcc vfnmsub132ss {ru-sae}, %xmm12, %xmm18, %xmm25
    \\6262ed009e8c9400080000 vfnmsub132pd 2048(%rsp,%rdx,4), %xmm18, %xmm25
    \\6262ed109e8b00040000 vfnmsub132pd 1024(%rbx){1to2}, %xmm18, %xmm25
    \\62f2ed289ecb {evex} vfnmsub132pd %ymm3, %ymm2, %ymm1
    \\6262ed309e4b7f vfnmsub132pd 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6262ed409e4d80 vfnmsub132pd -8192(%rbp), %zmm18, %zmm25
    \\6242ed709ecc vfnmsub132pd {rz-sae}, %zmm12, %zmm18, %zmm25
    \\6262ed009f4d80 vfnmsub132sd -1024(%rbp), %xmm18, %xmm25
    \\6242ed509fcc vfnmsub132sd {ru-sae}, %xmm12, %xmm18, %xmm25
    \\62666d009e08 vfnmsub132ph (%rax), %xmm18, %xmm25
    \\62666d109e4b7f vfnmsub132ph 254(%rbx){1to8}, %xmm18, %xmm25
    \\62160da69e4c8c03 vfnmsub132ph 96(%r12,%r9,4), %ymm30, %ymm9{%k6}{z}
    \\62666d309e0b vfnmsub132ph (%rbx){1to16}, %ymm18, %ymm25
    \\62666d509e8b00010000 vfnmsub132ph 256(%rbx){1to32}, %zmm18, %zmm25
    \\62466d509ecc vfnmsub132ph {ru-sae}, %zmm12, %zmm18, %zmm25
    \\62466d109fcc vfnmsub132sh {rn-sae}, %xmm12, %xmm18, %xmm25
    \\62466d509fcc vfnmsub132sh {ru-sae}, %xmm12, %xmm18, %xmm25
    \\62426d00a6cc vfmaddsub213ps %xmm12, %xmm18, %xmm25
    \\62626d10a60b vfmaddsub213ps (%rbx){1to4}, %xmm18, %xmm25
    \\62426d20a64c9d7f vfmaddsub213ps 4064(%r13,%rbx,4), %ymm18, %ymm25
    \\62626d30a68b00020000 vfmaddsub213ps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62426d50a6cc vfmaddsub213ps {ru-sae}, %zmm12, %zmm18, %zmm25
    \\62426d30a6cc vfmaddsub213ps {rd-sae}, %zmm12, %zmm18, %zmm25
    \\6202ed00a64c8c03 vfmaddsub213pd 48(%r12,%r9,4), %xmm18, %xmm25
    \\6262ed10a60b vfmaddsub213pd (%rbx){1to2}, %xmm18, %xmm25
    \\6262ed30a60b vfmaddsub213pd (%rbx){1to4}, %ymm18, %ymm25
    \\6262ed30a68b00040000 vfmaddsub213pd 1024(%rbx){1to4}, %ymm18, %ymm25
    \\6242ed70a6cc vfmaddsub213pd {rz-sae}, %zmm12, %zmm18, %zmm25
    \\6242ed50a6cc vfmaddsub213pd {ru-sae}, %zmm12, %zmm18, %zmm25
    \\62160d06a64c8c03 vfmaddsub213ph 48(%r12,%r9,4), %xmm30, %xmm9{%k6}
    \\62666d10a60b vfmaddsub213ph (%rbx){1to8}, %xmm18, %xmm25
    \\62360d20a6cf vfmaddsub213ph %ymm23, %ymm30, %ymm9
    \\62666d30a68b00010000 vfmaddsub213ph 256(%rbx){1to16}, %ymm18, %ymm25
    \\62666d40a608 vfmaddsub213ph (%rax), %zmm18, %zmm25
    \\62466d70a6cc vfmaddsub213ph {rz-sae}, %zmm12, %zmm18, %zmm25
    \\62f26d08a7cb {evex} vfmsubadd213ps %xmm3, %xmm2, %xmm1
    \\62626d10a70b vfmsubadd213ps (%rbx){1to4}, %xmm18, %xmm25
    \\62626d20a74d80 vfmsubadd213ps -4096(%rbp), %ymm18, %ymm25
    \\62626d30a78b00020000 vfmsubadd213ps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62026d40a74c8c03 vfmsubadd213ps 192(%r12,%r9,4), %zmm18, %zmm25
    \\62626d50a70b vfmsubadd213ps (%rbx){1to16}, %zmm18, %zmm25
    \\6262ed00a708 vfmsubadd213pd (%rax), %xmm18, %xmm25
    \\6262ed10a70b vfmsubadd213pd (%rbx){1to2}, %xmm18, %xmm25
    \\62128da6a74c8c03 vfmsubadd213pd 96(%r12,%r9,4), %ymm30, %ymm9{%k6}{z}
    \\6262ed30a78b00040000 vfmsubadd213pd 1024(%rbx){1to4}, %ymm18, %ymm25
    \\6262ed40a74d80 vfmsubadd213pd -8192(%rbp), %zmm18, %zmm25
    \\6262ed50a74b7f vfmsubadd213pd 1016(%rbx){1to8}, %zmm18, %zmm25
    \\62666d00a78c8a11000000 vfmsubadd213ph 17(%rdx,%rcx,4), %xmm18, %xmm25
    \\62666d10a70b vfmsubadd213ph (%rbx){1to8}, %xmm18, %xmm25
    \\62466d20a7cc vfmsubadd213ph %ymm12, %ymm18, %ymm25
    \\62666d30a78b00010000 vfmsubadd213ph 256(%rbx){1to16}, %ymm18, %ymm25
    \\62466d40a74c9d7f vfmsubadd213ph 8128(%r13,%rbx,4), %zmm18, %zmm25
    \\62666d50a78b00010000 vfmsubadd213ph 256(%rbx){1to32}, %zmm18, %zmm25
    \\62626d10a88b00020000 vfmadd213ps 512(%rbx){1to4}, %xmm18, %xmm25
    \\62626d10a80b vfmadd213ps (%rbx){1to4}, %xmm18, %xmm25
    \\62026d20a84c8c03 vfmadd213ps 96(%r12,%r9,4), %ymm18, %ymm25
    \\62626d30a88b00020000 vfmadd213ps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62626d40a88c9400200000 vfmadd213ps 8192(%rsp,%rdx,4), %zmm18, %zmm25
    \\62426d10a8cc vfmadd213ps {rn-sae}, %zmm12, %zmm18, %zmm25
    \\62426d30a9cc vfmadd213ss {rd-sae}, %xmm12, %xmm18, %xmm25
    \\62426d10a9cc vfmadd213ss {rn-sae}, %xmm12, %xmm18, %xmm25
    \\62128d06a84c8c03 vfmadd213pd 48(%r12,%r9,4), %xmm30, %xmm9{%k6}
    \\6262ed10a88b00040000 vfmadd213pd 1024(%rbx){1to2}, %xmm18, %xmm25
    \\62328d20a8cf vfmadd213pd %ymm23, %ymm30, %ymm9
    \\6262ed30a84b7f vfmadd213pd 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6242ed40a8cc vfmadd213pd %zmm12, %zmm18, %zmm25
    \\6262ed50a88b00040000 vfmadd213pd 1024(%rbx){1to8}, %zmm18, %zmm25
    \\62f2ed08a9cb {evex} vfmadd213sd %xmm3, %xmm2, %xmm1
    \\6242ed10a9cc vfmadd213sd {rn-sae}, %xmm12, %xmm18, %xmm25
    \\62666d00a84d80 vfmadd213ph -2048(%rbp), %xmm18, %xmm25
    \\62666d10a84b7f vfmadd213ph 254(%rbx){1to8}, %xmm18, %xmm25
    \\62666d30a84b7f vfmadd213ph 254(%rbx){1to16}, %ymm18, %ymm25
    \\62666d30a80b vfmadd213ph (%rbx){1to16}, %ymm18, %ymm25
    \\62666d40a808 vfmadd213ph (%rax), %zmm18, %zmm25
    \\62666d50a84b7f vfmadd213ph 254(%rbx){1to32}, %zmm18, %zmm25
    \\62666d00a94d80 vfmadd213sh -256(%rbp), %xmm18, %xmm25
    \\62466d10a9cc vfmadd213sh {rn-sae}, %xmm12, %xmm18, %xmm25
    \\62426d05aacc vfmsub213ps %xmm12, %xmm18, %xmm25{%k5}
    \\62626d10aa0b vfmsub213ps (%rbx){1to4}, %xmm18, %xmm25
    \\62626d20aa8c8a21000000 vfmsub213ps 33(%rdx,%rcx,4), %ymm18, %ymm25
    \\62626d30aa8b00020000 vfmsub213ps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62626d50aa0b vfmsub213ps (%rbx){1to16}, %zmm18, %zmm25
    \\62426d10abcc vfmsub213ss {rn-sae}, %xmm12, %xmm18, %xmm25
    \\6262ed10aa8b00040000 vfmsub213pd 1024(%rbx){1to2}, %xmm18, %xmm25
    \\6202ed20aa4c8c03 vfmsub213pd 96(%r12,%r9,4), %ymm18, %ymm25
    \\6262ed30aa4b7f vfmsub213pd 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6242ed10aacc vfmsub213pd {rn-sae}, %zmm12, %zmm18, %zmm25
    \\6242ed70aacc vfmsub213pd {rz-sae}, %zmm12, %zmm18, %zmm25
    \\62128d86ab4c8c03 vfmsub213sd 24(%r12,%r9,4), %xmm30, %xmm9{%k6}{z}
    \\6242ed10abcc vfmsub213sd {rn-sae}, %xmm12, %xmm18, %xmm25
    \\62160d06aa4c8c03 vfmsub213ph 48(%r12,%r9,4), %xmm30, %xmm9{%k6}
    \\62666d10aa4b7f vfmsub213ph 254(%rbx){1to8}, %xmm18, %xmm25
    \\62360d20aacf vfmsub213ph %ymm23, %ymm30, %ymm9
    \\62666d30aa0b vfmsub213ph (%rbx){1to16}, %ymm18, %ymm25
    \\62666d40aa8c9400200000 vfmsub213ph 8192(%rsp,%rdx,4), %zmm18, %zmm25
    \\62466d50aacc vfmsub213ph {ru-sae}, %zmm12, %zmm18, %zmm25
    \\62066d00ab4c8c03 vfmsub213sh 6(%r12,%r9,4), %xmm18, %xmm25
    \\62466d10abcc vfmsub213sh {rn-sae}, %xmm12, %xmm18, %xmm25
    \\62626d00ac4d80 vfnmadd213ps -2048(%rbp), %xmm18, %xmm25
    \\62626d10ac0b vfnmadd213ps (%rbx){1to4}, %xmm18, %xmm25
    \\62626d30ac4b7f vfnmadd213ps 508(%rbx){1to8}, %ymm18, %ymm25
    \\62626d30ac8b00020000 vfnmadd213ps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62426d40accc vfnmadd213ps %zmm12, %zmm18, %zmm25
    \\62426d30accc vfnmadd213ps {rd-sae}, %zmm12, %zmm18, %zmm25
    \\62320d82adcf vfnmadd213ss %xmm23, %xmm30, %xmm9{%k2}{z}
    \\62426d10adcc vfnmadd213ss {rn-sae}, %xmm12, %xmm18, %xmm25
    \\6242ed05accc vfnmadd213pd %xmm12, %xmm18, %xmm25{%k5}
    \\6262ed10ac8b00040000 vfnmadd213pd 1024(%rbx){1to2}, %xmm18, %xmm25
    \\6262ed20ac8c8a21000000 vfnmadd213pd 33(%rdx,%rcx,4), %ymm18, %ymm25
    \\6262ed30ac4b7f vfnmadd213pd 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6262ed40ac08 vfnmadd213pd (%rax), %zmm18, %zmm25
    \\6242ed10accc vfnmadd213pd {rn-sae}, %zmm12, %zmm18, %zmm25
    \\62128d06ad4c8c03 vfnmadd213sd 24(%r12,%r9,4), %xmm30, %xmm9{%k6}
    \\6242ed10adcc vfnmadd213sd {rn-sae}, %xmm12, %xmm18, %xmm25
    \\62666d10ac8b00010000 vfnmadd213ph 256(%rbx){1to8}, %xmm18, %xmm25
    \\62666d10ac4b7f vfnmadd213ph 254(%rbx){1to8}, %xmm18, %xmm25
    \\62066d20ac4c8c03 vfnmadd213ph 96(%r12,%r9,4), %ymm18, %ymm25
    \\62666d30ac0b vfnmadd213ph (%rbx){1to16}, %ymm18, %ymm25
    \\62666d50ac0b vfnmadd213ph (%rbx){1to32}, %zmm18, %zmm25
    \\62666d50ac8b00010000 vfnmadd213ph 256(%rbx){1to32}, %zmm18, %zmm25
    \\62666d00ad08 vfnmadd213sh (%rax), %xmm18, %xmm25
    \\62466d10adcc vfnmadd213sh {rn-sae}, %xmm12, %xmm18, %xmm25
    \\62120d06ae4c8c03 vfnmsub213ps 48(%r12,%r9,4), %xmm30, %xmm9{%k6}
    \\62626d10ae0b vfnmsub213ps (%rbx){1to4}, %xmm18, %xmm25
    \\62320d20aecf vfnmsub213ps %ymm23, %ymm30, %ymm9
    \\62626d30ae8b00020000 vfnmsub213ps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62426d10aecc vfnmsub213ps {rn-sae}, %zmm12, %zmm18, %zmm25
    \\62626d50ae4b7f vfnmsub213ps 508(%rbx){1to16}, %zmm18, %zmm25
    \\62426d05afcc vfnmsub213ss %xmm12, %xmm18, %xmm25{%k5}
    \\62426d10afcc vfnmsub213ss {rn-sae}, %xmm12, %xmm18, %xmm25
    \\6262ed00ae4d80 vfnmsub213pd -2048(%rbp), %xmm18, %xmm25
    \\6262ed10ae8b00040000 vfnmsub213pd 1024(%rbx){1to2}, %xmm18, %xmm25
    \\6262ed30ae4b7f vfnmsub213pd 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6262ed40ae8c9400200000 vfnmsub213pd 8192(%rsp,%rdx,4), %zmm18, %zmm25
    \\6262ed50ae0b vfnmsub213pd (%rbx){1to8}, %zmm18, %zmm25
    \\6262ed00af8c8a09000000 vfnmsub213sd 9(%rdx,%rcx,4), %xmm18, %xmm25
    \\6242ed10afcc vfnmsub213sd {rn-sae}, %xmm12, %xmm18, %xmm25
    \\62466d05aecc vfnmsub213ph %xmm12, %xmm18, %xmm25{%k5}
    \\62666d10ae4b7f vfnmsub213ph 254(%rbx){1to8}, %xmm18, %xmm25
    \\62666d20ae8c8a21000000 vfnmsub213ph 33(%rdx,%rcx,4), %ymm18, %ymm25
    \\62666d30ae0b vfnmsub213ph (%rbx){1to16}, %ymm18, %ymm25
    \\62466d40aecc vfnmsub213ph %zmm12, %zmm18, %zmm25
    \\62466d70aecc vfnmsub213ph {rz-sae}, %zmm12, %zmm18, %zmm25
    \\62466d70afcc vfnmsub213sh {rz-sae}, %xmm12, %xmm18, %xmm25
    \\62466d10afcc vfnmsub213sh {rn-sae}, %xmm12, %xmm18, %xmm25
    \\62626d10b68b00020000 vfmaddsub231ps 512(%rbx){1to4}, %xmm18, %xmm25
    \\62626d10b60b vfmaddsub231ps (%rbx){1to4}, %xmm18, %xmm25
    \\62026d20b64c8c03 vfmaddsub231ps 96(%r12,%r9,4), %ymm18, %ymm25
    \\62626d30b68b00020000 vfmaddsub231ps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62626d40b608 vfmaddsub231ps (%rax), %zmm18, %zmm25
    \\62426d50b6cc vfmaddsub231ps {ru-sae}, %zmm12, %zmm18, %zmm25
    \\62328d82b6cf vfmaddsub231pd %xmm23, %xmm30, %xmm9{%k2}{z}
    \\6262ed10b60b vfmaddsub231pd (%rbx){1to2}, %xmm18, %xmm25
    \\62128d26b64c8c03 vfmaddsub231pd 96(%r12,%r9,4), %ymm30, %ymm9{%k6}
    \\6262ed30b68b00040000 vfmaddsub231pd 1024(%rbx){1to4}, %ymm18, %ymm25
    \\6202ed40b64c8c03 vfmaddsub231pd 192(%r12,%r9,4), %zmm18, %zmm25
    \\6242ed70b6cc vfmaddsub231pd {rz-sae}, %zmm12, %zmm18, %zmm25
    \\62666d00b68c9400080000 vfmaddsub231ph 2048(%rsp,%rdx,4), %xmm18, %xmm25
    \\62666d10b60b vfmaddsub231ph (%rbx){1to8}, %xmm18, %xmm25
    \\62f66d28b6cb vfmaddsub231ph %ymm3, %ymm2, %ymm1
    \\62666d30b68b00010000 vfmaddsub231ph 256(%rbx){1to16}, %ymm18, %ymm25
    \\62666d40b64d80 vfmaddsub231ph -8192(%rbp), %zmm18, %zmm25
    \\62666d50b60b vfmaddsub231ph (%rbx){1to32}, %zmm18, %zmm25
    \\62626d10b74b7f vfmsubadd231ps 508(%rbx){1to4}, %xmm18, %xmm25
    \\62626d10b70b vfmsubadd231ps (%rbx){1to4}, %xmm18, %xmm25
    \\62626d20b708 vfmsubadd231ps (%rax), %ymm18, %ymm25
    \\62626d30b78b00020000 vfmsubadd231ps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62426d40b74c9d7f vfmsubadd231ps 8128(%r13,%rbx,4), %zmm18, %zmm25
    \\62626d50b74b7f vfmsubadd231ps 508(%rbx){1to16}, %zmm18, %zmm25
    \\6242ed05b7cc vfmsubadd231pd %xmm12, %xmm18, %xmm25{%k5}
    \\6262ed10b70b vfmsubadd231pd (%rbx){1to2}, %xmm18, %xmm25
    \\6262ed20b78c8a21000000 vfmsubadd231pd 33(%rdx,%rcx,4), %ymm18, %ymm25
    \\6262ed30b78b00040000 vfmsubadd231pd 1024(%rbx){1to4}, %ymm18, %ymm25
    \\6262ed40b78c9400200000 vfmsubadd231pd 8192(%rsp,%rdx,4), %zmm18, %zmm25
    \\6262ed50b78b00040000 vfmsubadd231pd 1024(%rbx){1to8}, %zmm18, %zmm25
    \\62466d00b74c9d7f vfmsubadd231ph 2032(%r13,%rbx,4), %xmm18, %xmm25
    \\62666d10b70b vfmsubadd231ph (%rbx){1to8}, %xmm18, %xmm25
    \\62666d30b78b00010000 vfmsubadd231ph 256(%rbx){1to16}, %ymm18, %ymm25
    \\62666d40b78c8a41000000 vfmsubadd231ph 65(%rdx,%rcx,4), %zmm18, %zmm25
    \\62466d10b7cc vfmsubadd231ph {rn-sae}, %zmm12, %zmm18, %zmm25
    \\62626d10b80b vfmadd231ps (%rbx){1to4}, %xmm18, %xmm25
    \\62320da2b8cf vfmadd231ps %ymm23, %ymm30, %ymm9{%k2}{z}
    \\62626d30b88b00020000 vfmadd231ps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62120d46b84c8c03 vfmadd231ps 192(%r12,%r9,4), %zmm30, %zmm9{%k6}
    \\62426d30b8cc vfmadd231ps {rd-sae}, %zmm12, %zmm18, %zmm25
    \\62626d00b908 vfmadd231ss (%rax), %xmm18, %xmm25
    \\62426d50b9cc vfmadd231ss {ru-sae}, %xmm12, %xmm18, %xmm25
    \\6262ed00b88c9400080000 vfmadd231pd 2048(%rsp,%rdx,4), %xmm18, %xmm25
    \\6262ed10b88b00040000 vfmadd231pd 1024(%rbx){1to2}, %xmm18, %xmm25
    \\62f2ed28b8cb {evex} vfmadd231pd %ymm3, %ymm2, %ymm1
    \\6262ed30b84b7f vfmadd231pd 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6242ed45b8cc vfmadd231pd %zmm12, %zmm18, %zmm25{%k5}
    \\6242ed10b8cc vfmadd231pd {rn-sae}, %zmm12, %zmm18, %zmm25
    \\6242ed05b9cc vfmadd231sd %xmm12, %xmm18, %xmm25{%k5}
    \\6242ed50b9cc vfmadd231sd {ru-sae}, %xmm12, %xmm18, %xmm25
    \\62666d00b808 vfmadd231ph (%rax), %xmm18, %xmm25
    \\62666d10b84b7f vfmadd231ph 254(%rbx){1to8}, %xmm18, %xmm25
    \\62160da6b84c8c03 vfmadd231ph 96(%r12,%r9,4), %ymm30, %ymm9{%k6}{z}
    \\62666d30b80b vfmadd231ph (%rbx){1to16}, %ymm18, %ymm25
    \\62666d40b84d80 vfmadd231ph -8192(%rbp), %zmm18, %zmm25
    \\62666d50b88b00010000 vfmadd231ph 256(%rbx){1to32}, %zmm18, %zmm25
    \\62666d00b98c8a03000000 vfmadd231sh 3(%rdx,%rcx,4), %xmm18, %xmm25
    \\62466d50b9cc vfmadd231sh {ru-sae}, %xmm12, %xmm18, %xmm25
    \\62426d00bacc vfmsub231ps %xmm12, %xmm18, %xmm25
    \\62626d10ba0b vfmsub231ps (%rbx){1to4}, %xmm18, %xmm25
    \\62426d20ba4c9d7f vfmsub231ps 4064(%r13,%rbx,4), %ymm18, %ymm25
    \\62626d30ba8b00020000 vfmsub231ps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62626d50ba8b00020000 vfmsub231ps 512(%rbx){1to16}, %zmm18, %zmm25
    \\62626d50ba4b7f vfmsub231ps 508(%rbx){1to16}, %zmm18, %zmm25
    \\62426d70bbcc vfmsub231ss {rz-sae}, %xmm12, %xmm18, %xmm25
    \\62426d50bbcc vfmsub231ss {ru-sae}, %xmm12, %xmm18, %xmm25
    \\6262ed10ba0b vfmsub231pd (%rbx){1to2}, %xmm18, %xmm25
    \\6262ed10ba8b00040000 vfmsub231pd 1024(%rbx){1to2}, %xmm18, %xmm25
    \\62328da2bacf vfmsub231pd %ymm23, %ymm30, %ymm9{%k2}{z}
    \\6262ed30ba4b7f vfmsub231pd 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6242ed50bacc vfmsub231pd {ru-sae}, %zmm12, %zmm18, %zmm25
    \\6262ed50ba0b vfmsub231pd (%rbx){1to8}, %zmm18, %zmm25
    \\62328d00bbcf vfmsub231sd %xmm23, %xmm30, %xmm9
    \\6242ed50bbcc vfmsub231sd {ru-sae}, %xmm12, %xmm18, %xmm25
    \\62666d00ba8c9400080000 vfmsub231ph 2048(%rsp,%rdx,4), %xmm18, %xmm25
    \\62666d10ba4b7f vfmsub231ph 254(%rbx){1to8}, %xmm18, %xmm25
    \\62f66d28bacb vfmsub231ph %ymm3, %ymm2, %ymm1
    \\62666d30ba0b vfmsub231ph (%rbx){1to16}, %ymm18, %ymm25
    \\62160d46ba4c8c03 vfmsub231ph 192(%r12,%r9,4), %zmm30, %zmm9{%k6}
    \\62466d70bacc vfmsub231ph {rz-sae}, %zmm12, %zmm18, %zmm25
    \\62666d00bb8c9400010000 vfmsub231sh 256(%rsp,%rdx,4), %xmm18, %xmm25
    \\62466d50bbcc vfmsub231sh {ru-sae}, %xmm12, %xmm18, %xmm25
    \\62626d00bc08 vfnmadd231ps (%rax), %xmm18, %xmm25
    \\62626d10bc0b vfnmadd231ps (%rbx){1to4}, %xmm18, %xmm25
    \\62120da6bc4c8c03 vfnmadd231ps 96(%r12,%r9,4), %ymm30, %ymm9{%k6}{z}
    \\62626d30bc8b00020000 vfnmadd231ps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62426d45bccc vfnmadd231ps %zmm12, %zmm18, %zmm25{%k5}
    \\62426d50bccc vfnmadd231ps {ru-sae}, %zmm12, %zmm18, %zmm25
    \\62426d50bdcc vfnmadd231ss {ru-sae}, %xmm12, %xmm18, %xmm25
    \\6242ed00bccc vfnmadd231pd %xmm12, %xmm18, %xmm25
    \\6262ed10bc8b00040000 vfnmadd231pd 1024(%rbx){1to2}, %xmm18, %xmm25
    \\6242ed20bc4c9d7f vfnmadd231pd 4064(%r13,%rbx,4), %ymm18, %ymm25
    \\6262ed30bc4b7f vfnmadd231pd 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6262ed40bc4d80 vfnmadd231pd -8192(%rbp), %zmm18, %zmm25
    \\6242ed30bccc vfnmadd231pd {rd-sae}, %zmm12, %zmm18, %zmm25
    \\6242ed00bdcc vfnmadd231sd %xmm12, %xmm18, %xmm25
    \\6242ed50bdcc vfnmadd231sd {ru-sae}, %xmm12, %xmm18, %xmm25
    \\62666d10bc0b vfnmadd231ph (%rbx){1to8}, %xmm18, %xmm25
    \\62666d10bc4b7f vfnmadd231ph 254(%rbx){1to8}, %xmm18, %xmm25
    \\62360da2bccf vfnmadd231ph %ymm23, %ymm30, %ymm9{%k2}{z}
    \\62666d30bc0b vfnmadd231ph (%rbx){1to16}, %ymm18, %ymm25
    \\62666d50bc8b00010000 vfnmadd231ph 256(%rbx){1to32}, %zmm18, %zmm25
    \\62466d10bccc vfnmadd231ph {rn-sae}, %zmm12, %zmm18, %zmm25
    \\62466d00bd4c9d7f vfnmadd231sh 254(%r13,%rbx,4), %xmm18, %xmm25
    \\62466d50bdcc vfnmadd231sh {ru-sae}, %xmm12, %xmm18, %xmm25
    \\62626d00be8c9400080000 vfnmsub231ps 2048(%rsp,%rdx,4), %xmm18, %xmm25
    \\62626d10be0b vfnmsub231ps (%rbx){1to4}, %xmm18, %xmm25
    \\62f26d28becb {evex} vfnmsub231ps %ymm3, %ymm2, %ymm1
    \\62626d30be8b00020000 vfnmsub231ps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62426d50becc vfnmsub231ps {ru-sae}, %zmm12, %zmm18, %zmm25
    \\62626d50be8b00020000 vfnmsub231ps 512(%rbx){1to16}, %zmm18, %zmm25
    \\62426d30bfcc vfnmsub231ss {rd-sae}, %xmm12, %xmm18, %xmm25
    \\62426d50bfcc vfnmsub231ss {ru-sae}, %xmm12, %xmm18, %xmm25
    \\6262ed00be08 vfnmsub231pd (%rax), %xmm18, %xmm25
    \\6262ed10be8b00040000 vfnmsub231pd 1024(%rbx){1to2}, %xmm18, %xmm25
    \\62128da6be4c8c03 vfnmsub231pd 96(%r12,%r9,4), %ymm30, %ymm9{%k6}{z}
    \\6262ed30be4b7f vfnmsub231pd 1016(%rbx){1to4}, %ymm18, %ymm25
    \\62128d46be4c8c03 vfnmsub231pd 192(%r12,%r9,4), %zmm30, %zmm9{%k6}
    \\6262ed50be4b7f vfnmsub231pd 1016(%rbx){1to8}, %zmm18, %zmm25
    \\62f2ed08bfcb {evex} vfnmsub231sd %xmm3, %xmm2, %xmm1
    \\6242ed50bfcc vfnmsub231sd {ru-sae}, %xmm12, %xmm18, %xmm25
    \\62466d00becc vfnmsub231ph %xmm12, %xmm18, %xmm25
    \\62666d10be4b7f vfnmsub231ph 254(%rbx){1to8}, %xmm18, %xmm25
    \\62466d20be4c9d7f vfnmsub231ph 4064(%r13,%rbx,4), %ymm18, %ymm25
    \\62666d30be0b vfnmsub231ph (%rbx){1to16}, %ymm18, %ymm25
    \\62466d45becc vfnmsub231ph %zmm12, %zmm18, %zmm25{%k5}
    \\62666d50be0b vfnmsub231ph (%rbx){1to32}, %zmm18, %zmm25
    \\62666d00bf4d80 vfnmsub231sh -256(%rbp), %xmm18, %xmm25
    \\62466d50bfcc vfnmsub231sh {ru-sae}, %xmm12, %xmm18, %xmm25
    \\62666e10560b vfmaddcph (%rbx){1to4}, %xmm18, %xmm25
    \\62360ea256cf vfmaddcph %ymm23, %ymm30, %ymm9{%k2}{z}
    \\62666e30568b00020000 vfmaddcph 512(%rbx){1to8}, %ymm18, %ymm25
    \\62666e40564d80 vfmaddcph -8192(%rbp), %zmm18, %zmm25
    \\62466e7056cc vfmaddcph {rz-sae}, %zmm12, %zmm18, %zmm25
    \\62466e1057cc vfmaddcsh {rn-sae}, %xmm12, %xmm18, %xmm25
    \\62466e5057cc vfmaddcsh {ru-sae}, %xmm12, %xmm18, %xmm25
    \\62666f00568c9400080000 vfcmaddcph 2048(%rsp,%rdx,4), %xmm18, %xmm25
    \\62666f10568b00020000 vfcmaddcph 512(%rbx){1to4}, %xmm18, %xmm25
    \\62f66f2856cb vfcmaddcph %ymm3, %ymm2, %ymm1
    \\62666f30564b7f vfcmaddcph 508(%rbx){1to8}, %ymm18, %ymm25
    \\62666f50568b00020000 vfcmaddcph 512(%rbx){1to16}, %zmm18, %zmm25
    \\62466f5056cc vfcmaddcph {ru-sae}, %zmm12, %zmm18, %zmm25
    \\62160f86574c8c03 vfcmaddcsh 12(%r12,%r9,4), %xmm30, %xmm9{%k6}{z}
    \\62466f5057cc vfcmaddcsh {ru-sae}, %xmm12, %xmm18, %xmm25
    \\62666e00d608 vfmulcph (%rax), %xmm18, %xmm25
    \\62666e10d64b7f vfmulcph 508(%rbx){1to4}, %xmm18, %xmm25
    \\62160ea6d64c8c03 vfmulcph 96(%r12,%r9,4), %ymm30, %ymm9{%k6}{z}
    \\62666e30d60b vfmulcph (%rbx){1to8}, %ymm18, %ymm25
    \\62466e50d6cc vfmulcph {ru-sae}, %zmm12, %zmm18, %zmm25
    \\62466e30d6cc vfmulcph {rd-sae}, %zmm12, %zmm18, %zmm25
    \\62066e00d74c8c03 vfmulcsh 12(%r12,%r9,4), %xmm18, %xmm25
    \\62466e50d7cc vfmulcsh {ru-sae}, %xmm12, %xmm18, %xmm25
    \\62466f00d6cc vfcmulcph %xmm12, %xmm18, %xmm25
    \\62666f10d60b vfcmulcph (%rbx){1to4}, %xmm18, %xmm25
    \\62466f20d64c9d7f vfcmulcph 4064(%r13,%rbx,4), %ymm18, %ymm25
    \\62666f30d68b00020000 vfcmulcph 512(%rbx){1to8}, %ymm18, %ymm25
    \\62160f46d64c8c03 vfcmulcph 192(%r12,%r9,4), %zmm30, %zmm9{%k6}
    \\62466f10d6cc vfcmulcph {rn-sae}, %zmm12, %zmm18, %zmm25
    \\62360f82d7cf vfcmulcsh %xmm23, %xmm30, %xmm9{%k2}{z}
    \\62466f50d7cc vfcmulcsh {ru-sae}, %xmm12, %xmm18, %xmm25
    \\62636d10500b07 vrangeps $7, (%rbx){1to4}, %xmm18, %xmm25
    \\62636d10508b0002000007 vrangeps $7, 512(%rbx){1to4}, %xmm18, %xmm25
    \\62330da250cf01 vrangeps $1, %ymm23, %ymm30, %ymm9{%k2}{z}
    \\62636d30504b7f07 vrangeps $7, 508(%rbx){1to8}, %ymm18, %ymm25
    \\62636d40504d8007 vrangeps $7, -8192(%rbp), %zmm18, %zmm25
    \\62636d50500b07 vrangeps $7, (%rbx){1to16}, %zmm18, %zmm25
    \\62338d0050cf05 vrangepd $5, %xmm23, %xmm30, %xmm9
    \\6263ed10508b0004000007 vrangepd $7, 1024(%rbx){1to2}, %xmm18, %xmm25
    \\6263ed20508c940010000007 vrangepd $7, 4096(%rsp,%rdx,4), %ymm18, %ymm25
    \\6263ed30504b7f07 vrangepd $7, 1016(%rbx){1to4}, %ymm18, %ymm25
    \\62138d46504c8c0307 vrangepd $7, 192(%r12,%r9,4), %zmm30, %zmm9{%k6}
    \\6243ed1050cc01 vrangepd $1, {sae}, %zmm12, %zmm18, %zmm25
    \\62036d00514c8c0307 vrangess $7, 12(%r12,%r9,4), %xmm18, %xmm25
    \\62436d1051cc01 vrangess $1, {sae}, %xmm12, %xmm18, %xmm25
    \\62f3ed0851cb05 vrangesd $5, %xmm3, %xmm2, %xmm1
    \\6243ed1051cc01 vrangesd $1, {sae}, %xmm12, %xmm18, %xmm25
    \\62636d00540807 vfixupimmps $7, (%rax), %xmm18, %xmm25
    \\62636d10540b07 vfixupimmps $7, (%rbx){1to4}, %xmm18, %xmm25
    \\62130da6544c8c0307 vfixupimmps $7, 96(%r12,%r9,4), %ymm30, %ymm9{%k6}{z}
    \\62636d30548b0002000007 vfixupimmps $7, 512(%rbx){1to8}, %ymm18, %ymm25
    \\62130dc6544c8c0307 vfixupimmps $7, 192(%r12,%r9,4), %zmm30, %zmm9{%k6}{z}
    \\62636d50540b07 vfixupimmps $7, (%rbx){1to16}, %zmm18, %zmm25
    \\6263ed00548c8a1100000007 vfixupimmpd $7, 17(%rdx,%rcx,4), %xmm18, %xmm25
    \\6263ed10540b07 vfixupimmpd $7, (%rbx){1to2}, %xmm18, %xmm25
    \\6243ed2054cc05 vfixupimmpd $5, %ymm12, %ymm18, %ymm25
    \\6263ed30548b0004000007 vfixupimmpd $7, 1024(%rbx){1to4}, %ymm18, %ymm25
    \\62f3ed4854cb05 vfixupimmpd $5, %zmm3, %zmm2, %zmm1
    \\6243ed1054cc01 vfixupimmpd $1, {sae}, %zmm12, %zmm18, %zmm25
    \\62036d00554c8c0307 vfixupimmss $7, 12(%r12,%r9,4), %xmm18, %xmm25
    \\62436d1055cc01 vfixupimmss $1, {sae}, %xmm12, %xmm18, %xmm25
    \\62f3ed0855cb05 vfixupimmsd $5, %xmm3, %xmm2, %xmm1
    \\6243ed1055cc01 vfixupimmsd $1, {sae}, %xmm12, %xmm18, %xmm25
    \\62637d18560b07 vreduceps $7, (%rbx){1to4}, %xmm25
    \\62637d18564b7f07 vreduceps $7, 508(%rbx){1to4}, %xmm25
    \\62137daa56ce01 vreduceps $1, %ymm30, %ymm9{%k2}{z}
    \\62637d38560b07 vreduceps $7, (%rbx){1to8}, %ymm25
    \\62237d4856ca05 vreduceps $5, %zmm18, %zmm25
    \\62637d58560b07 vreduceps $7, (%rbx){1to16}, %zmm25
    \\6213fd0856ce05 vreducepd $5, %xmm30, %xmm9
    \\6263fd18564b7f07 vreducepd $7, 1016(%rbx){1to2}, %xmm25
    \\6263fd28568c940010000007 vreducepd $7, 4096(%rsp,%rdx,4), %ymm25
    \\6263fd38560b07 vreducepd $7, (%rbx){1to4}, %ymm25
    \\6223fd1856ca01 vreducepd $1, {sae}, %zmm18, %zmm25
    \\62036d00574c8c0307 vreducess $7, 12(%r12,%r9,4), %xmm18, %xmm25
    \\62436d1057cc01 vreducess $1, {sae}, %xmm12, %xmm18, %xmm25
    \\62f3ed0857cb05 vreducesd $5, %xmm3, %xmm2, %xmm1
    \\6243ed1057cc01 vreducesd $1, {sae}, %xmm12, %xmm18, %xmm25
    \\62637c08560807 vreduceph $7, (%rax), %xmm25
    \\62637c18568b0001000007 vreduceph $7, 256(%rbx){1to8}, %xmm25
    \\62137cae564c8c0307 vreduceph $7, 96(%r12,%r9,4), %ymm9{%k6}{z}
    \\62637c38564b7f07 vreduceph $7, 254(%rbx){1to16}, %ymm25
    \\62637c48560807 vreduceph $7, (%rax), %zmm25
    \\62637c58560b07 vreduceph $7, (%rbx){1to32}, %zmm25
    \\62f36c0857cb05 vreducesh $5, %xmm3, %xmm2, %xmm1
    \\62436c1057cc01 vreducesh $1, {sae}, %xmm12, %xmm18, %xmm25
    \\62237d0826ca05 vgetmantps $5, %xmm18, %xmm25
    \\62637d18264b7f07 vgetmantps $7, 508(%rbx){1to4}, %xmm25
    \\62437d28264c9d7f07 vgetmantps $7, 4064(%r13,%rbx,4), %ymm25
    \\62637d38260b07 vgetmantps $7, (%rbx){1to8}, %ymm25
    \\62f37d4826ca05 vgetmantps $5, %zmm2, %zmm1
    \\62637d58260b07 vgetmantps $7, (%rbx){1to16}, %zmm25
    \\6203fd08264c8c0307 vgetmantpd $7, 48(%r12,%r9,4), %xmm25
    \\6263fd18264b7f07 vgetmantpd $7, 1016(%rbx){1to2}, %xmm25
    \\6263fd38260b07 vgetmantpd $7, (%rbx){1to4}, %ymm25
    \\6213fdca26ce01 vgetmantpd $1, %zmm30, %zmm9{%k2}{z}
    \\6223fd1826ca01 vgetmantpd $1, {sae}, %zmm18, %zmm25
    \\62036d00274c8c0307 vgetmantss $7, 12(%r12,%r9,4), %xmm18, %xmm25
    \\62436d1027cc01 vgetmantss $1, {sae}, %xmm12, %xmm18, %xmm25
    \\62f3ed0827cb05 vgetmantsd $5, %xmm3, %xmm2, %xmm1
    \\6243ed1027cc01 vgetmantsd $1, {sae}, %xmm12, %xmm18, %xmm25
    \\62637c08268c940008000007 vgetmantph $7, 2048(%rsp,%rdx,4), %xmm25
    \\62637c18268b0001000007 vgetmantph $7, 256(%rbx){1to8}, %xmm25
    \\62f37c2826ca05 vgetmantph $5, %ymm2, %ymm1
    \\62637c38264b7f07 vgetmantph $7, 254(%rbx){1to16}, %ymm25
    \\62237c1826ca01 vgetmantph $1, {sae}, %zmm18, %zmm25
    \\62637c58260b07 vgetmantph $7, (%rbx){1to32}, %zmm25
    \\62f36c0827cb05 vgetmantsh $5, %xmm3, %xmm2, %xmm1
    \\62436c1027cc01 vgetmantsh $1, {sae}, %xmm12, %xmm18, %xmm25
    \\62637d08080807 vrndscaleps $7, (%rax), %xmm25
    \\62637d18084b7f07 vrndscaleps $7, 508(%rbx){1to4}, %xmm25
    \\62137dae084c8c0307 vrndscaleps $7, 96(%r12,%r9,4), %ymm9{%k6}{z}
    \\62637d38080b07 vrndscaleps $7, (%rbx){1to8}, %ymm25
    \\62637d58088b0002000007 vrndscaleps $7, 512(%rbx){1to16}, %zmm25
    \\62637d58080b07 vrndscaleps $7, (%rbx){1to16}, %zmm25
    \\6263fd08098c8a1100000007 vrndscalepd $7, 17(%rdx,%rcx,4), %xmm25
    \\6263fd18094b7f07 vrndscalepd $7, 1016(%rbx){1to2}, %xmm25
    \\6223fd2809ca05 vrndscalepd $5, %ymm18, %ymm25
    \\6263fd38090b07 vrndscalepd $7, (%rbx){1to4}, %ymm25
    \\6223fd4d09ca01 vrndscalepd $1, %zmm18, %zmm25{%k5}
    \\6223fd1809ca01 vrndscalepd $1, {sae}, %zmm18, %zmm25
    \\62637c18088b0001000007 vrndscaleph $7, 256(%rbx){1to8}, %xmm25
    \\62637c18084b7f07 vrndscaleph $7, 254(%rbx){1to8}, %xmm25
    \\62037c28084c8c0307 vrndscaleph $7, 96(%r12,%r9,4), %ymm25
    \\62637c38080b07 vrndscaleph $7, (%rbx){1to16}, %ymm25
    \\62037c48084c8c0307 vrndscaleph $7, 192(%r12,%r9,4), %zmm25
    \\62637c58088b0001000007 vrndscaleph $7, 256(%rbx){1to32}, %zmm25
    \\62f36d080acb05 vrndscaless $5, %xmm3, %xmm2, %xmm1
    \\62436d100acc01 vrndscaless $1, {sae}, %xmm12, %xmm18, %xmm25
    \\6203ed000b4c8c0307 vrndscalesd $7, 24(%r12,%r9,4), %xmm18, %xmm25
    \\6243ed100bcc01 vrndscalesd $1, {sae}, %xmm12, %xmm18, %xmm25
    \\62f36c080acb05 vrndscalesh $5, %xmm3, %xmm2, %xmm1
    \\62436c100acc01 vrndscalesh $1, {sae}, %xmm12, %xmm18, %xmm25
    \\62627d08428c9400080000 vgetexpps 2048(%rsp,%rdx,4), %xmm25
    \\62627d18424b7f vgetexpps 508(%rbx){1to4}, %xmm25
    \\62f27d2842ca vgetexpps %ymm2, %ymm1
    \\62627d38420b vgetexpps (%rbx){1to8}, %ymm25
    \\62627d58424b7f vgetexpps 508(%rbx){1to16}, %zmm25
    \\62627d58420b vgetexpps (%rbx){1to16}, %zmm25
    \\6262fd18424b7f vgetexppd 1016(%rbx){1to2}, %xmm25
    \\6262fd284208 vgetexppd (%rax), %ymm25
    \\6262fd38420b vgetexppd (%rbx){1to4}, %ymm25
    \\6212fd4842ce vgetexppd %zmm30, %zmm9
    \\6222fd1842ca vgetexppd {sae}, %zmm18, %zmm25
    \\62026d00434c8c03 vgetexpss 12(%r12,%r9,4), %xmm18, %xmm25
    \\62426d1043cc vgetexpss {sae}, %xmm12, %xmm18, %xmm25
    \\62f2ed0843cb vgetexpsd %xmm3, %xmm2, %xmm1
    \\6242ed1043cc vgetexpsd {sae}, %xmm12, %xmm18, %xmm25
    \\62267d0842ca vgetexpph %xmm18, %xmm25
    \\62667d18428b00010000 vgetexpph 256(%rbx){1to8}, %xmm25
    \\62467d28424c9d7f vgetexpph 4064(%r13,%rbx,4), %ymm25
    \\62667d38424b7f vgetexpph 254(%rbx){1to16}, %ymm25
    \\62267d4d42ca vgetexpph %zmm18, %zmm25{%k5}
    \\62667d58420b vgetexpph (%rbx){1to32}, %zmm25
    \\62f66d0843cb vgetexpsh %xmm3, %xmm2, %xmm1
    \\62466d1043cc vgetexpsh {sae}, %xmm12, %xmm18, %xmm25
    \\62626d102c0b vscalefps (%rbx){1to4}, %xmm18, %xmm25
    \\62626d102c4b7f vscalefps 508(%rbx){1to4}, %xmm18, %xmm25
    \\62320da22ccf vscalefps %ymm23, %ymm30, %ymm9{%k2}{z}
    \\62626d302c0b vscalefps (%rbx){1to8}, %ymm18, %ymm25
    \\62626d402c4d80 vscalefps -8192(%rbp), %zmm18, %zmm25
    \\62626d502c0b vscalefps (%rbx){1to16}, %zmm18, %zmm25
    \\62328d002ccf vscalefpd %xmm23, %xmm30, %xmm9
    \\6262ed102c4b7f vscalefpd 1016(%rbx){1to2}, %xmm18, %xmm25
    \\6262ed202c8c9400100000 vscalefpd 4096(%rsp,%rdx,4), %ymm18, %ymm25
    \\6262ed302c0b vscalefpd (%rbx){1to4}, %ymm18, %ymm25
    \\6242ed402c4c9d7f vscalefpd 8128(%r13,%rbx,4), %zmm18, %zmm25
    \\6262ed502c4b7f vscalefpd 1016(%rbx){1to8}, %zmm18, %zmm25
    \\62426d702dcc vscalefss {rz-sae}, %xmm12, %xmm18, %xmm25
    \\62426d302dcc vscalefss {rd-sae}, %xmm12, %xmm18, %xmm25
    \\62128d062d4c8c03 vscalefsd 24(%r12,%r9,4), %xmm30, %xmm9{%k6}
    \\6242ed502dcc vscalefsd {ru-sae}, %xmm12, %xmm18, %xmm25
    \\62666d002c08 vscalefph (%rax), %xmm18, %xmm25
    \\62666d102c8b00010000 vscalefph 256(%rbx){1to8}, %xmm18, %xmm25
    \\62160da62c4c8c03 vscalefph 96(%r12,%r9,4), %ymm30, %ymm9{%k6}{z}
    \\62666d302c4b7f vscalefph 254(%rbx){1to16}, %ymm18, %ymm25
    \\62466d502ccc vscalefph {ru-sae}, %zmm12, %zmm18, %zmm25
    \\62666d002d08 vscalefsh (%rax), %xmm18, %xmm25
    \\62466d502dcc vscalefsh {ru-sae}, %xmm12, %xmm18, %xmm25
    \\62227d084cca vrcp14ps %xmm18, %xmm25
    \\62627d184c4b7f vrcp14ps 508(%rbx){1to4}, %xmm25
    \\62427d284c4c9d7f vrcp14ps 4064(%r13,%rbx,4), %ymm25
    \\62627d384c0b vrcp14ps (%rbx){1to8}, %ymm25
    \\62627d584c8b00020000 vrcp14ps 512(%rbx){1to16}, %zmm25
    \\6202fd084c4c8c03 vrcp14pd 48(%r12,%r9,4), %xmm25
    \\6262fd184c4b7f vrcp14pd 1016(%rbx){1to2}, %xmm25
    \\6262fd384c0b vrcp14pd (%rbx){1to4}, %ymm25
    \\6212fdca4cce vrcp14pd %zmm30, %zmm9{%k2}{z}
    \\6262fd584c8b00040000 vrcp14pd 1024(%rbx){1to8}, %zmm25
    \\62320d824dcf vrcp14ss %xmm23, %xmm30, %xmm9{%k2}{z}
    \\62128d064d4c8c03 vrcp14sd 24(%r12,%r9,4), %xmm30, %xmm9{%k6}
    \\62667d084c8c9400080000 vrcpph 2048(%rsp,%rdx,4), %xmm25
    \\62667d184c8b00010000 vrcpph 256(%rbx){1to8}, %xmm25
    \\62f67d284cca vrcpph %ymm2, %ymm1
    \\62667d384c4b7f vrcpph 254(%rbx){1to16}, %ymm25
    \\62667d484c4d80 vrcpph -8192(%rbp), %zmm25
    \\62667d584c0b vrcpph (%rbx){1to32}, %zmm25
    \\62f66d084dcb vrcpsh %xmm3, %xmm2, %xmm1
    \\62627d084e08 vrsqrt14ps (%rax), %xmm25
    \\62627d184e4b7f vrsqrt14ps 508(%rbx){1to4}, %xmm25
    \\62127dae4e4c8c03 vrsqrt14ps 96(%r12,%r9,4), %ymm9{%k6}{z}
    \\62627d384e0b vrsqrt14ps (%rbx){1to8}, %ymm25
    \\62227d4d4eca vrsqrt14ps %zmm18, %zmm25{%k5}
    \\62627d584e8b00020000 vrsqrt14ps 512(%rbx){1to16}, %zmm25
    \\6262fd084e8c8a11000000 vrsqrt14pd 17(%rdx,%rcx,4), %xmm25
    \\6262fd184e4b7f vrsqrt14pd 1016(%rbx){1to2}, %xmm25
    \\6222fd284eca vrsqrt14pd %ymm18, %ymm25
    \\6262fd384e0b vrsqrt14pd (%rbx){1to4}, %ymm25
    \\6242fd484e4c9d7f vrsqrt14pd 8128(%r13,%rbx,4), %zmm25
    \\6262fd584e8b00040000 vrsqrt14pd 1024(%rbx){1to8}, %zmm25
    \\62626d004f8c8a05000000 vrsqrt14ss 5(%rdx,%rcx,4), %xmm18, %xmm25
    \\62328d824fcf vrsqrt14sd %xmm23, %xmm30, %xmm9{%k2}{z}
    \\62667d184e0b vrsqrtph (%rbx){1to8}, %xmm25
    \\62667d184e8b00010000 vrsqrtph 256(%rbx){1to8}, %xmm25
    \\62167daa4ece vrsqrtph %ymm30, %ymm9{%k2}{z}
    \\62667d384e4b7f vrsqrtph 254(%rbx){1to16}, %ymm25
    \\62167d4e4e4c8c03 vrsqrtph 192(%r12,%r9,4), %zmm9{%k6}
    \\62667d584e0b vrsqrtph (%rbx){1to32}, %zmm25
    \\62066d004f4c8c03 vrsqrtsh 6(%r12,%r9,4), %xmm18, %xmm25
    \\62d37d08664c9d7f07 vfpclasspsx $7, 2032(%r13,%rbx,4), %k1
    \\62f37d18664b7f07 vfpclasspsx $7, 508(%rbx){1to4}, %k1
    \\62f37d2866ca05 vfpclassps $5, %ymm2, %k1
    \\62f37d38660b07 vfpclasspsy $7, (%rbx){1to8}, %k1
    \\62d37d48664c9d7f07 vfpclasspsz $7, 8128(%r13,%rbx,4), %k1
    \\62f37d58668b0002000007 vfpclasspsz $7, 512(%rbx){1to16}, %k1
    \\62f3fd0866ca05 vfpclasspd $5, %xmm2, %k1
    \\62f3fd18664b7f07 vfpclasspdx $7, 1016(%rbx){1to2}, %k1
    \\62d3fd28664c9d7f07 vfpclasspdy $7, 4064(%r13,%rbx,4), %k1
    \\62f3fd38660b07 vfpclasspdy $7, (%rbx){1to4}, %k1
    \\62f3fd4866ca05 vfpclasspd $5, %zmm2, %k1
    \\62f3fd58668b0004000007 vfpclasspdz $7, 1024(%rbx){1to8}, %k1
    \\62937d0e674c8c0307 vfpclassss $7, 12(%r12,%r9,4), %k1{%k6}
    \\62f3fd08674d8007 vfpclasssd $7, -1024(%rbp), %k1
    \\62d37c08664c9d7f07 vfpclassphx $7, 2032(%r13,%rbx,4), %k1
    \\62f37c18668b0001000007 vfpclassphx $7, 256(%rbx){1to8}, %k1
    \\62f37c2866ca05 vfpclassph $5, %ymm2, %k1
    \\62f37c38664b7f07 vfpclassphy $7, 254(%rbx){1to16}, %k1
    \\62d37c48664c9d7f07 vfpclassphz $7, 8128(%r13,%rbx,4), %k1
    \\62f37c58660b07 vfpclassphz $7, (%rbx){1to32}, %k1
    \\62b37c0867ca05 vfpclasssh $5, %xmm18, %k1
    \\62027d08184c8c03 vbroadcastss 12(%r12,%r9,4), %xmm25
    \\62f27d2818ca {evex} vbroadcastss %xmm2, %ymm1
    \\62627d48184d80 vbroadcastss -512(%rbp), %zmm25
    \\6222fd2819ca vbroadcastsd %xmm18, %ymm25
    \\6242fd48194c9d7f vbroadcastsd 1016(%r13,%rbx,4), %zmm25
    \\62127d2819ce vbroadcastf32x2 %xmm30, %ymm9
    \\62627d48198c9400040000 vbroadcastf32x2 1024(%rsp,%rdx,4), %zmm25
    \\62127d2e1a4c8c03 vbroadcastf32x4 48(%r12,%r9,4), %ymm9{%k6}
    \\62627d481a8c8a11000000 vbroadcastf32x4 17(%rdx,%rcx,4), %zmm25
    \\6262fd281a8c9400080000 vbroadcastf64x2 2048(%rsp,%rdx,4), %ymm25
    \\6242fd481a4c9d7f vbroadcastf64x2 2032(%r13,%rbx,4), %zmm25
    \\62627d481b4d80 vbroadcastf32x8 -4096(%rbp), %zmm25
    \\6202fd481b4c8c03 vbroadcastf64x4 96(%r12,%r9,4), %zmm25
    \\62027d08594c8c03 vbroadcasti32x2 24(%r12,%r9,4), %xmm25
    \\62f27d2859ca vbroadcasti32x2 %xmm2, %ymm1
    \\62627d48594d80 vbroadcasti32x2 -1024(%rbp), %zmm25
    \\62627d285a8c8a11000000 vbroadcasti32x4 17(%rdx,%rcx,4), %ymm25
    \\62627d485a8c9400080000 vbroadcasti32x4 2048(%rsp,%rdx,4), %zmm25
    \\6242fd285a4c9d7f vbroadcasti64x2 2032(%r13,%rbx,4), %ymm25
    \\6262fd485a4d80 vbroadcasti64x2 -2048(%rbp), %zmm25
    \\62027d485b4c8c03 vbroadcasti32x8 96(%r12,%r9,4), %zmm25
    \\6262fd485b08 vbroadcasti64x4 (%rax), %zmm25
    \\62127d8a78ce vpbroadcastb %xmm30, %xmm9{%k2}{z}
    \\62127d2e784c8c03 vpbroadcastb 3(%r12,%r9,4), %ymm9{%k6}
    \\62627d487808 vpbroadcastb (%rax), %zmm25
    \\62127d8e794c8c03 vpbroadcastw 6(%r12,%r9,4), %xmm9{%k6}{z}
    \\62027d28794c8c03 vpbroadcastw 6(%r12,%r9,4), %ymm25
    \\62f27d4879ca vpbroadcastw %xmm2, %zmm1
    \\62627d08584d80 vpbroadcastd -512(%rbp), %xmm25
    \\62227d2858ca vpbroadcastd %xmm18, %ymm25
    \\62427d48584c9d7f vpbroadcastd 508(%r13,%rbx,4), %zmm25
    \\6212fd0859ce vpbroadcastq %xmm30, %xmm9
    \\6262fd28598c9400040000 vpbroadcastq 1024(%rsp,%rdx,4), %ymm25
    \\6222fd4d59ca vpbroadcastq %xmm18, %zmm25{%k5}
    \\62627d087aca vpbroadcastb %edx, %xmm25
    \\62627d2d7aca vpbroadcastb %edx, %ymm25{%k5}
    \\62f27d487aca vpbroadcastb %edx, %zmm1
    \\62727d087bce vpbroadcastw %esi, %xmm9
    \\62727daa7bce vpbroadcastw %esi, %ymm9{%k2}{z}
    \\62627d487bca vpbroadcastw %edx, %zmm25
    \\62627d0d7cca vpbroadcastd %edx, %xmm25{%k5}
    \\62f27d287cca vpbroadcastd %edx, %ymm1
    \\62727d487cce vpbroadcastd %esi, %zmm9
    \\6272fd8a7cce vpbroadcastq %rsi, %xmm9{%k2}{z}
    \\6262fd287cca vpbroadcastq %rdx, %ymm25
    \\6262fd4d7cca vpbroadcastq %rdx, %zmm25{%k5}
    \\62f2fe082aca vpbroadcastmb2q %k2, %xmm1
    \\6262fe282aca vpbroadcastmb2q %k2, %ymm25
    \\6272fe482ace vpbroadcastmb2q %k6, %zmm9
    \\62f27e083aca vpbroadcastmw2d %k2, %xmm1
    \\62627e283aca vpbroadcastmw2d %k2, %ymm25
    \\62727e483ace vpbroadcastmw2d %k6, %zmm9
    \\62036d20184c8c0307 vinsertf32x4 $7, 48(%r12,%r9,4), %ymm18, %ymm25
    \\62f36d4818cb05 vinsertf32x4 $5, %xmm3, %zmm2, %zmm1
    \\62037d2e19748c0307 vextractf32x4 $7, %ymm30, 48(%r12,%r9,4){%k6}
    \\62837d4819548c0307 vextractf32x4 $7, %zmm18, 48(%r12,%r9,4)
    \\62436d20384c9d7f07 vinserti32x4 $7, 2032(%r13,%rbx,4), %ymm18, %ymm25
    \\62330d4038cf05 vinserti32x4 $5, %xmm23, %zmm30, %zmm9
    \\62837d2d39d101 vextracti32x4 $1, %ymm18, %xmm25{%k5}
    \\62e37d4839948a1100000007 vextracti32x4 $7, %zmm18, 17(%rdx,%rcx,4)
    \\6263ed20188c8a1100000007 vinsertf64x2 $7, 17(%rdx,%rcx,4), %ymm18, %ymm25
    \\62338dc218cf01 vinsertf64x2 $1, %xmm23, %zmm30, %zmm9{%k2}{z}
    \\62e3fd2819558007 vextractf64x2 $7, %ymm18, -2048(%rbp)
    \\6243fd4819f105 vextractf64x2 $5, %zmm30, %xmm9
    \\62138da6384c8c0307 vinserti64x2 $7, 48(%r12,%r9,4), %ymm30, %ymm9{%k6}{z}
    \\6203ed40384c8c0307 vinserti64x2 $7, 48(%r12,%r9,4), %zmm18, %zmm25
    \\6203fd2e39748c0307 vextracti64x2 $7, %ymm30, 48(%r12,%r9,4){%k6}
    \\6283fd4839548c0307 vextracti64x2 $7, %zmm18, 48(%r12,%r9,4)
    \\62436d401acc05 vinsertf32x8 $5, %ymm12, %zmm18, %zmm25
    \\62c37d481b549d7f07 vextractf32x8 $7, %zmm18, 4064(%r13,%rbx,4)
    \\62330d403acf05 vinserti32x8 $5, %ymm23, %zmm30, %zmm9
    \\62e37d483b948a2100000007 vextracti32x8 $7, %zmm18, 33(%rdx,%rcx,4)
    \\6243ed451acc01 vinsertf64x4 $1, %ymm12, %zmm18, %zmm25{%k5}
    \\62f3fd481bd105 vextractf64x4 $5, %zmm2, %ymm1
    \\62338dc23acf01 vinserti64x4 $1, %ymm23, %zmm30, %zmm9{%k2}{z}
    \\6243fd483bf105 vextracti64x4 $5, %zmm30, %ymm9
    \\62f36d0821cb05 {evex} vinsertps $5, %xmm3, %xmm2, %xmm1
    \\62e37d081794940002000007 vextractps $7, %xmm18, 512(%rsp,%rdx,4)
    \\62917d08c5ce05 vpextrw $5, %xmm30, %ecx
    \\62e37d08141007 vpextrb $7, %xmm18, (%rax)
    \\62b17d08c5ca05 vpextrw $5, %xmm18, %ecx
    \\62e37d0816948a0500000007 vpextrd $7, %xmm18, 5(%rdx,%rcx,4)
    \\62c3fd0816549d7f07 vpextrq $7, %xmm18, 1016(%r13,%rbx,4)
    \\62036d00204c8c0307 vpinsrb $7, 3(%r12,%r9,4), %xmm18, %xmm25
    \\62710d00c4cf05 vpinsrw $5, %edi, %xmm30, %xmm9
    \\62f36d0822cb05 {evex} vpinsrd $5, %ebx, %xmm2, %xmm1
    \\6263ed00228c940004000007 vpinsrq $7, 1024(%rsp,%rdx,4), %xmm18, %xmm25
    \\62636d10034b7f07 valignd $7, 508(%rbx){1to4}, %xmm18, %xmm25
    \\62636d20030807 valignd $7, (%rax), %ymm18, %ymm25
    \\62636d30030b07 valignd $7, (%rbx){1to8}, %ymm18, %ymm25
    \\62130dc6034c8c0307 valignd $7, 192(%r12,%r9,4), %zmm30, %zmm9{%k6}{z}
    \\62636d50038b0002000007 valignd $7, 512(%rbx){1to16}, %zmm18, %zmm25
    \\6243ed0503cc01 valignq $1, %xmm12, %xmm18, %xmm25{%k5}
    \\6263ed10034b7f07 valignq $7, 1016(%rbx){1to2}, %xmm18, %xmm25
    \\6263ed20038c8a2100000007 valignq $7, 33(%rdx,%rcx,4), %ymm18, %ymm25
    \\6263ed30030b07 valignq $7, (%rbx){1to4}, %ymm18, %ymm25
    \\6243ed4003cc05 valignq $5, %zmm12, %zmm18, %zmm25
    \\6263ed50038b0004000007 valignq $7, 1024(%rbx){1to8}, %zmm18, %zmm25
    \\62636d000f4d8007 vpalignr $7, -2048(%rbp), %xmm18, %xmm25
    \\62436d200fcc05 vpalignr $5, %ymm12, %ymm18, %ymm25
    \\62436d400f4c9d7f07 vpalignr $7, 8128(%r13,%rbx,4), %zmm18, %zmm25
    \\62626d30360b vpermd (%rbx){1to8}, %ymm18, %ymm25
    \\62626d30364b7f vpermd 508(%rbx){1to8}, %ymm18, %ymm25
    \\62320dc236cf vpermd %zmm23, %zmm30, %zmm9{%k2}{z}
    \\62626d50360b vpermd (%rbx){1to16}, %zmm18, %zmm25
    \\62128d26364c8c03 vpermq 96(%r12,%r9,4), %ymm30, %ymm9{%k6}
    \\6262ed30368b00040000 vpermq 1024(%rbx){1to4}, %ymm18, %ymm25
    \\62328d4036cf vpermq %zmm23, %zmm30, %zmm9
    \\6262ed50364b7f vpermq 1016(%rbx){1to8}, %zmm18, %zmm25
    \\62626d20168c9400100000 vpermps 4096(%rsp,%rdx,4), %ymm18, %ymm25
    \\62626d30160b vpermps (%rbx){1to8}, %ymm18, %ymm25
    \\62f26d4816cb vpermps %zmm3, %zmm2, %zmm1
    \\62626d50168b00020000 vpermps 512(%rbx){1to16}, %zmm18, %zmm25
    \\6262ed20164d80 vpermpd -4096(%rbp), %ymm18, %ymm25
    \\6262ed30164b7f vpermpd 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6262ed50164b7f vpermpd 1016(%rbx){1to8}, %zmm18, %zmm25
    \\6262ed50160b vpermpd (%rbx){1to8}, %zmm18, %zmm25
    \\6263fd28000807 vpermq $7, (%rax), %ymm25
    \\6263fd38008b0004000007 vpermq $7, 1024(%rbx){1to4}, %ymm25
    \\6213fdce004c8c0307 vpermq $7, 192(%r12,%r9,4), %zmm9{%k6}{z}
    \\6263fd58004b7f07 vpermq $7, 1016(%rbx){1to8}, %zmm25
    \\6223fd2d01ca01 vpermpd $1, %ymm18, %ymm25{%k5}
    \\6263fd38010b07 vpermpd $7, (%rbx){1to4}, %ymm25
    \\6263fd48018c8a4100000007 vpermpd $7, 65(%rdx,%rcx,4), %zmm25
    \\6263fd58018b0004000007 vpermpd $7, 1024(%rbx){1to8}, %zmm25
    \\62426d0076cc vpermi2d %xmm12, %xmm18, %xmm25
    \\62626d10764b7f vpermi2d 508(%rbx){1to4}, %xmm18, %xmm25
    \\62426d20764c9d7f vpermi2d 4064(%r13,%rbx,4), %ymm18, %ymm25
    \\62626d30760b vpermi2d (%rbx){1to8}, %ymm18, %ymm25
    \\62626d50768b00020000 vpermi2d 512(%rbx){1to16}, %zmm18, %zmm25
    \\6202ed00764c8c03 vpermi2q 48(%r12,%r9,4), %xmm18, %xmm25
    \\6262ed10764b7f vpermi2q 1016(%rbx){1to2}, %xmm18, %xmm25
    \\6262ed30760b vpermi2q (%rbx){1to4}, %ymm18, %ymm25
    \\62328dc276cf vpermi2q %zmm23, %zmm30, %zmm9{%k2}{z}
    \\6262ed50768b00040000 vpermi2q 1024(%rbx){1to8}, %zmm18, %zmm25
    \\62120d06774c8c03 vpermi2ps 48(%r12,%r9,4), %xmm30, %xmm9{%k6}
    \\62626d10774b7f vpermi2ps 508(%rbx){1to4}, %xmm18, %xmm25
    \\62320d2077cf vpermi2ps %ymm23, %ymm30, %ymm9
    \\62626d30770b vpermi2ps (%rbx){1to8}, %ymm18, %ymm25
    \\62626d40778c9400200000 vpermi2ps 8192(%rsp,%rdx,4), %zmm18, %zmm25
    \\62626d50778b00020000 vpermi2ps 512(%rbx){1to16}, %zmm18, %zmm25
    \\62f2ed0877cb vpermi2pd %xmm3, %xmm2, %xmm1
    \\6262ed10774b7f vpermi2pd 1016(%rbx){1to2}, %xmm18, %xmm25
    \\6262ed20774d80 vpermi2pd -4096(%rbp), %ymm18, %ymm25
    \\6262ed30770b vpermi2pd (%rbx){1to4}, %ymm18, %ymm25
    \\6262ed50774b7f vpermi2pd 1016(%rbx){1to8}, %zmm18, %zmm25
    \\6262ed50778b00040000 vpermi2pd 1024(%rbx){1to8}, %zmm18, %zmm25
    \\62626d007e08 vpermt2d (%rax), %xmm18, %xmm25
    \\62626d107e4b7f vpermt2d 508(%rbx){1to4}, %xmm18, %xmm25
    \\62120da67e4c8c03 vpermt2d 96(%r12,%r9,4), %ymm30, %ymm9{%k6}{z}
    \\62626d307e0b vpermt2d (%rbx){1to8}, %ymm18, %ymm25
    \\62426d457ecc vpermt2d %zmm12, %zmm18, %zmm25{%k5}
    \\62626d507e8b00020000 vpermt2d 512(%rbx){1to16}, %zmm18, %zmm25
    \\6262ed007e8c8a11000000 vpermt2q 17(%rdx,%rcx,4), %xmm18, %xmm25
    \\6262ed107e4b7f vpermt2q 1016(%rbx){1to2}, %xmm18, %xmm25
    \\6242ed207ecc vpermt2q %ymm12, %ymm18, %ymm25
    \\6262ed307e0b vpermt2q (%rbx){1to4}, %ymm18, %ymm25
    \\6242ed407e4c9d7f vpermt2q 8128(%r13,%rbx,4), %zmm18, %zmm25
    \\6262ed507e8b00040000 vpermt2q 1024(%rbx){1to8}, %zmm18, %zmm25
    \\62626d107f8b00020000 vpermt2ps 512(%rbx){1to4}, %xmm18, %xmm25
    \\62626d107f4b7f vpermt2ps 508(%rbx){1to4}, %xmm18, %xmm25
    \\62026d207f4c8c03 vpermt2ps 96(%r12,%r9,4), %ymm18, %ymm25
    \\62626d307f0b vpermt2ps (%rbx){1to8}, %ymm18, %ymm25
    \\62626d507f0b vpermt2ps (%rbx){1to16}, %zmm18, %zmm25
    \\62626d507f8b00020000 vpermt2ps 512(%rbx){1to16}, %zmm18, %zmm25
    \\62328d827fcf vpermt2pd %xmm23, %xmm30, %xmm9{%k2}{z}
    \\6262ed107f4b7f vpermt2pd 1016(%rbx){1to2}, %xmm18, %xmm25
    \\62128d267f4c8c03 vpermt2pd 96(%r12,%r9,4), %ymm30, %ymm9{%k6}
    \\6262ed307f0b vpermt2pd (%rbx){1to4}, %ymm18, %ymm25
    \\62328d407fcf vpermt2pd %zmm23, %zmm30, %zmm9
    \\6262ed507f8b00040000 vpermt2pd 1024(%rbx){1to8}, %zmm18, %zmm25
    \\62626d000c8c9400080000 vpermilps 2048(%rsp,%rdx,4), %xmm18, %xmm25
    \\62626d100c4b7f vpermilps 508(%rbx){1to4}, %xmm18, %xmm25
    \\62f26d280ccb {evex} vpermilps %ymm3, %ymm2, %ymm1
    \\62626d300c0b vpermilps (%rbx){1to8}, %ymm18, %ymm25
    \\62626d400c4d80 vpermilps -8192(%rbp), %zmm18, %zmm25
    \\62626d500c8b00020000 vpermilps 512(%rbx){1to16}, %zmm18, %zmm25
    \\6262ed100d4b7f vpermilpd 1016(%rbx){1to2}, %xmm18, %xmm25
    \\6262ed200d08 vpermilpd (%rax), %ymm18, %ymm25
    \\6262ed300d0b vpermilpd (%rbx){1to4}, %ymm18, %ymm25
    \\62128dc60d4c8c03 vpermilpd 192(%r12,%r9,4), %zmm30, %zmm9{%k6}{z}
    \\6262ed500d8b00040000 vpermilpd 1024(%rbx){1to8}, %zmm18, %zmm25
    \\62237d0d04ca01 vpermilps $1, %xmm18, %xmm25{%k5}
    \\62637d18044b7f07 vpermilps $7, 508(%rbx){1to4}, %xmm25
    \\62637d28048c8a2100000007 vpermilps $7, 33(%rdx,%rcx,4), %ymm25
    \\62637d38040b07 vpermilps $7, (%rbx){1to8}, %ymm25
    \\62237d4804ca05 vpermilps $5, %zmm18, %zmm25
    \\62637d58048b0002000007 vpermilps $7, 512(%rbx){1to16}, %zmm25
    \\6243fd08054c9d7f07 vpermilpd $7, 2032(%r13,%rbx,4), %xmm25
    \\6263fd18054b7f07 vpermilpd $7, 1016(%rbx){1to2}, %xmm25
    \\6263fd38058b0004000007 vpermilpd $7, 1024(%rbx){1to4}, %ymm25
    \\6263fd38050b07 vpermilpd $7, (%rbx){1to4}, %ymm25
    \\6203fd48054c8c0307 vpermilpd $7, 192(%r12,%r9,4), %zmm25
    \\6263fd58058b0004000007 vpermilpd $7, 1024(%rbx){1to8}, %zmm25
    \\62636d30230b07 vshuff32x4 $7, (%rbx){1to8}, %ymm18, %ymm25
    \\62636d30234b7f07 vshuff32x4 $7, 508(%rbx){1to8}, %ymm18, %ymm25
    \\62330dc223cf01 vshuff32x4 $1, %zmm23, %zmm30, %zmm9{%k2}{z}
    \\62636d50230b07 vshuff32x4 $7, (%rbx){1to16}, %zmm18, %zmm25
    \\62138d26234c8c0307 vshuff64x2 $7, 96(%r12,%r9,4), %ymm30, %ymm9{%k6}
    \\6263ed30238b0004000007 vshuff64x2 $7, 1024(%rbx){1to4}, %ymm18, %ymm25
    \\62338d4023cf05 vshuff64x2 $5, %zmm23, %zmm30, %zmm9
    \\6263ed50234b7f07 vshuff64x2 $7, 1016(%rbx){1to8}, %zmm18, %zmm25
    \\62636d20438c940010000007 vshufi32x4 $7, 4096(%rsp,%rdx,4), %ymm18, %ymm25
    \\62636d30430b07 vshufi32x4 $7, (%rbx){1to8}, %ymm18, %ymm25
    \\62f36d4843cb05 vshufi32x4 $5, %zmm3, %zmm2, %zmm1
    \\62636d50438b0002000007 vshufi32x4 $7, 512(%rbx){1to16}, %zmm18, %zmm25
    \\6263ed20434d8007 vshufi64x2 $7, -4096(%rbp), %ymm18, %ymm25
    \\6263ed30434b7f07 vshufi64x2 $7, 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6263ed50434b7f07 vshufi64x2 $7, 1016(%rbx){1to8}, %zmm18, %zmm25
    \\6263ed50430b07 vshufi64x2 $7, (%rbx){1to8}, %zmm18, %zmm25
    \\62617d08700807 vpshufd $7, (%rax), %xmm25
    \\62617d18708b0002000007 vpshufd $7, 512(%rbx){1to4}, %xmm25
    \\62117dae704c8c0307 vpshufd $7, 96(%r12,%r9,4), %ymm9{%k6}{z}
    \\62617d38704b7f07 vpshufd $7, 508(%rbx){1to8}, %ymm25
    \\62217d4d70ca01 vpshufd $1, %zmm18, %zmm25{%k5}
    \\62617d58700b07 vpshufd $7, (%rbx){1to16}, %zmm25
    \\62117e8e704c8c0307 vpshufhw $7, 48(%r12,%r9,4), %xmm9{%k6}{z}
    \\62017e28704c8c0307 vpshufhw $7, 96(%r12,%r9,4), %ymm25
    \\62f17e4870ca05 vpshufhw $5, %zmm2, %zmm1
    \\62617f08704d8007 vpshuflw $7, -2048(%rbp), %xmm25
    \\62217f2870ca05 vpshuflw $5, %ymm18, %ymm25
    \\62417f48704c9d7f07 vpshuflw $7, 8128(%r13,%rbx,4), %zmm25
    \\62427d8a8af1 vcompressps %xmm30, %xmm9{%k2}{z}
    \\62027d2e8a748c03 vcompressps %ymm30, 12(%r12,%r9,4){%k6}
    \\62827d488a548c03 vcompressps %zmm18, 12(%r12,%r9,4)
    \\6282fd088ad1 vcompresspd %xmm18, %xmm25
    \\62c2fd288a549d7f vcompresspd %ymm18, 1016(%r13,%rbx,4)
    \\6282fd4d8ad1 vcompresspd %zmm18, %zmm25{%k5}
    \\62e27d088b948a05000000 vpcompressd %xmm18, 5(%rdx,%rcx,4)
    \\62e27d288b10 vpcompressd %ymm18, (%rax)
    \\62f27d488bd1 vpcompressd %zmm2, %zmm1
    \\62e2fd088b5580 vpcompressq %xmm18, -1024(%rbp)
    \\6242fd288bf1 vpcompressq %ymm30, %ymm9
    \\62e2fd488b949400040000 vpcompressq %zmm18, 1024(%rsp,%rdx,4)
    \\62427d08884c9d7f vexpandps 508(%r13,%rbx,4), %xmm25
    \\62127d2888ce vexpandps %ymm30, %ymm9
    \\62627d48888c9400020000 vexpandps 512(%rsp,%rdx,4), %zmm25
    \\6222fd0d88ca vexpandpd %xmm18, %xmm25{%k5}
    \\6262fd28888c8a09000000 vexpandpd 9(%rdx,%rcx,4), %ymm25
    \\6212fdca88ce vexpandpd %zmm30, %zmm9{%k2}{z}
    \\62127d0e894c8c03 vpexpandd 12(%r12,%r9,4), %xmm9{%k6}
    \\62627d288908 vpexpandd (%rax), %ymm25
    \\62127dce894c8c03 vpexpandd 12(%r12,%r9,4), %zmm9{%k6}{z}
    \\6202fd08894c8c03 vpexpandq 24(%r12,%r9,4), %xmm25
    \\62f2fd2889ca vpexpandq %ymm2, %ymm1
    \\6262fd48894d80 vpexpandq -1024(%rbp), %zmm25
    \\62427d8a63f1 vpcompressb %xmm30, %xmm9{%k2}{z}
    \\62027d2e63748c03 vpcompressb %ymm30, 3(%r12,%r9,4){%k6}
    \\62827d4863548c03 vpcompressb %zmm18, 3(%r12,%r9,4)
    \\6282fd0863d1 vpcompressw %xmm18, %xmm25
    \\62c2fd2863549d7f vpcompressw %ymm18, 254(%r13,%rbx,4)
    \\6282fd4d63d1 vpcompressw %zmm18, %zmm25{%k5}
    \\62127d8a62ce vpexpandb %xmm30, %xmm9{%k2}{z}
    \\62127d2e624c8c03 vpexpandb 3(%r12,%r9,4), %ymm9{%k6}
    \\62627d486208 vpexpandb (%rax), %zmm25
    \\6212fd8e624c8c03 vpexpandw 6(%r12,%r9,4), %xmm9{%k6}{z}
    \\6202fd28624c8c03 vpexpandw 6(%r12,%r9,4), %ymm25
    \\62f2fd4862ca vpexpandw %zmm2, %zmm1
    \\62f26d0865cb vblendmps %xmm3, %xmm2, %xmm1
    \\62626d10658b00020000 vblendmps 512(%rbx){1to4}, %xmm18, %xmm25
    \\62626d20654d80 vblendmps -4096(%rbp), %ymm18, %ymm25
    \\62626d30654b7f vblendmps 508(%rbx){1to8}, %ymm18, %ymm25
    \\62626d50654b7f vblendmps 508(%rbx){1to16}, %zmm18, %zmm25
    \\62626d50650b vblendmps (%rbx){1to16}, %zmm18, %zmm25
    \\6262ed006508 vblendmpd (%rax), %xmm18, %xmm25
    \\6262ed10658b00040000 vblendmpd 1024(%rbx){1to2}, %xmm18, %xmm25
    \\62128da6654c8c03 vblendmpd 96(%r12,%r9,4), %ymm30, %ymm9{%k6}{z}
    \\6262ed30654b7f vblendmpd 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6242ed4565cc vblendmpd %zmm12, %zmm18, %zmm25{%k5}
    \\6262ed50650b vblendmpd (%rbx){1to8}, %zmm18, %zmm25
    \\62626d00648c8a11000000 vpblendmd 17(%rdx,%rcx,4), %xmm18, %xmm25
    \\62626d10648b00020000 vpblendmd 512(%rbx){1to4}, %xmm18, %xmm25
    \\62426d2064cc vpblendmd %ymm12, %ymm18, %ymm25
    \\62626d30644b7f vpblendmd 508(%rbx){1to8}, %ymm18, %ymm25
    \\62426d40644c9d7f vpblendmd 8128(%r13,%rbx,4), %zmm18, %zmm25
    \\62626d50640b vpblendmd (%rbx){1to16}, %zmm18, %zmm25
    \\6262ed10648b00040000 vpblendmq 1024(%rbx){1to2}, %xmm18, %xmm25
    \\6202ed20644c8c03 vpblendmq 96(%r12,%r9,4), %ymm18, %ymm25
    \\6262ed30644b7f vpblendmq 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6262ed50640b vpblendmq (%rbx){1to8}, %zmm18, %zmm25
    \\62f26d0866cb vpblendmb %xmm3, %xmm2, %xmm1
    \\62626d20664d80 vpblendmb -4096(%rbp), %ymm18, %ymm25
    \\62426d4066cc vpblendmb %zmm12, %zmm18, %zmm25
    \\6242ed00664c9d7f vpblendmw 2032(%r13,%rbx,4), %xmm18, %xmm25
    \\62328d2066cf vpblendmw %ymm23, %ymm30, %ymm9
    \\6262ed40668c9400200000 vpblendmw 8192(%rsp,%rdx,4), %zmm18, %zmm25
    \\62426d058dcc vpermb %xmm12, %xmm18, %xmm25{%k5}
    \\62626d208d8c8a21000000 vpermb 33(%rdx,%rcx,4), %ymm18, %ymm25
    \\62320dc28dcf vpermb %zmm23, %zmm30, %zmm9{%k2}{z}
    \\62128d068d4c8c03 vpermw 48(%r12,%r9,4), %xmm30, %xmm9{%k6}
    \\6262ed208d08 vpermw (%rax), %ymm18, %ymm25
    \\62128dc68d4c8c03 vpermw 192(%r12,%r9,4), %zmm30, %zmm9{%k6}{z}
    \\62026d00754c8c03 vpermi2b 48(%r12,%r9,4), %xmm18, %xmm25
    \\62f26d2875cb vpermi2b %ymm3, %ymm2, %ymm1
    \\62626d40754d80 vpermi2b -8192(%rbp), %zmm18, %zmm25
    \\6242ed0075cc vpermi2w %xmm12, %xmm18, %xmm25
    \\6242ed20754c9d7f vpermi2w 4064(%r13,%rbx,4), %ymm18, %ymm25
    \\62328d4075cf vpermi2w %zmm23, %zmm30, %zmm9
    \\62626d007d8c9400080000 vpermt2b 2048(%rsp,%rdx,4), %xmm18, %xmm25
    \\62426d257dcc vpermt2b %ymm12, %ymm18, %ymm25{%k5}
    \\62626d407d8c8a41000000 vpermt2b 65(%rdx,%rcx,4), %zmm18, %zmm25
    \\62328d827dcf vpermt2w %xmm23, %xmm30, %xmm9{%k2}{z}
    \\62128d267d4c8c03 vpermt2w 96(%r12,%r9,4), %ymm30, %ymm9{%k6}
    \\6262ed407d08 vpermt2w (%rax), %zmm18, %zmm25
    \\62110d86fc4c8c03 vpaddb 48(%r12,%r9,4), %xmm30, %xmm9{%k6}{z}
    \\62016d20fc4c8c03 vpaddb 96(%r12,%r9,4), %ymm18, %ymm25
    \\62f16d48fccb vpaddb %zmm3, %zmm2, %zmm1
    \\62616d00fd4d80 vpaddw -2048(%rbp), %xmm18, %xmm25
    \\62416d20fdcc vpaddw %ymm12, %ymm18, %ymm25
    \\62416d40fd4c9d7f vpaddw 8128(%r13,%rbx,4), %zmm18, %zmm25
    \\62310d00eccf vpaddsb %xmm23, %xmm30, %xmm9
    \\62616d20ec8c9400100000 vpaddsb 4096(%rsp,%rdx,4), %ymm18, %ymm25
    \\62416d45eccc vpaddsb %zmm12, %zmm18, %zmm25{%k5}
    \\62616d00ed8c8a11000000 vpaddsw 17(%rdx,%rcx,4), %xmm18, %xmm25
    \\62310da2edcf vpaddsw %ymm23, %ymm30, %ymm9{%k2}{z}
    \\62110d46ed4c8c03 vpaddsw 192(%r12,%r9,4), %zmm30, %zmm9{%k6}
    \\62616d00dc08 vpaddusb (%rax), %xmm18, %xmm25
    \\62110da6dc4c8c03 vpaddusb 96(%r12,%r9,4), %ymm30, %ymm9{%k6}{z}
    \\62016d40dc4c8c03 vpaddusb 192(%r12,%r9,4), %zmm18, %zmm25
    \\62f16d08ddcb {evex} vpaddusw %xmm3, %xmm2, %xmm1
    \\62616d20dd4d80 vpaddusw -4096(%rbp), %ymm18, %ymm25
    \\62416d40ddcc vpaddusw %zmm12, %zmm18, %zmm25
    \\62416d00f84c9d7f vpsubb 2032(%r13,%rbx,4), %xmm18, %xmm25
    \\62310d20f8cf vpsubb %ymm23, %ymm30, %ymm9
    \\62616d40f88c9400200000 vpsubb 8192(%rsp,%rdx,4), %zmm18, %zmm25
    \\62416d05f9cc vpsubw %xmm12, %xmm18, %xmm25{%k5}
    \\62616d20f98c8a21000000 vpsubw 33(%rdx,%rcx,4), %ymm18, %ymm25
    \\62310dc2f9cf vpsubw %zmm23, %zmm30, %zmm9{%k2}{z}
    \\62110d06e84c8c03 vpsubsb 48(%r12,%r9,4), %xmm30, %xmm9{%k6}
    \\62616d20e808 vpsubsb (%rax), %ymm18, %ymm25
    \\62110dc6e84c8c03 vpsubsb 192(%r12,%r9,4), %zmm30, %zmm9{%k6}{z}
    \\62016d00e94c8c03 vpsubsw 48(%r12,%r9,4), %xmm18, %xmm25
    \\62f16d28e9cb {evex} vpsubsw %ymm3, %ymm2, %ymm1
    \\62616d40e94d80 vpsubsw -8192(%rbp), %zmm18, %zmm25
    \\62416d00d8cc vpsubusb %xmm12, %xmm18, %xmm25
    \\62416d20d84c9d7f vpsubusb 4064(%r13,%rbx,4), %ymm18, %ymm25
    \\62310d40d8cf vpsubusb %zmm23, %zmm30, %zmm9
    \\62616d00d98c9400080000 vpsubusw 2048(%rsp,%rdx,4), %xmm18, %xmm25
    \\62416d25d9cc vpsubusw %ymm12, %ymm18, %ymm25{%k5}
    \\62616d40d98c8a41000000 vpsubusw 65(%rdx,%rcx,4), %zmm18, %zmm25
    \\62310d82e0cf vpavgb %xmm23, %xmm30, %xmm9{%k2}{z}
    \\62110d26e04c8c03 vpavgb 96(%r12,%r9,4), %ymm30, %ymm9{%k6}
    \\62616d40e008 vpavgb (%rax), %zmm18, %zmm25
    \\62110d86e34c8c03 vpavgw 48(%r12,%r9,4), %xmm30, %xmm9{%k6}{z}
    \\62016d20e34c8c03 vpavgw 96(%r12,%r9,4), %ymm18, %ymm25
    \\62f16d48e3cb vpavgw %zmm3, %zmm2, %zmm1
    \\62616d00f54d80 vpmaddwd -2048(%rbp), %xmm18, %xmm25
    \\62416d20f5cc vpmaddwd %ymm12, %ymm18, %ymm25
    \\62416d40f54c9d7f vpmaddwd 8128(%r13,%rbx,4), %zmm18, %zmm25
    \\62310d00e4cf vpmulhuw %xmm23, %xmm30, %xmm9
    \\62616d20e48c9400100000 vpmulhuw 4096(%rsp,%rdx,4), %ymm18, %ymm25
    \\62416d45e4cc vpmulhuw %zmm12, %zmm18, %zmm25{%k5}
    \\62616d00e58c8a11000000 vpmulhw 17(%rdx,%rcx,4), %xmm18, %xmm25
    \\62310da2e5cf vpmulhw %ymm23, %ymm30, %ymm9{%k2}{z}
    \\62110d46e54c8c03 vpmulhw 192(%r12,%r9,4), %zmm30, %zmm9{%k6}
    \\62616d00d508 vpmullw (%rax), %xmm18, %xmm25
    \\62110da6d54c8c03 vpmullw 96(%r12,%r9,4), %ymm30, %ymm9{%k6}{z}
    \\62016d40d54c8c03 vpmullw 192(%r12,%r9,4), %zmm18, %zmm25
    \\62f16d08eacb {evex} vpminsw %xmm3, %xmm2, %xmm1
    \\62616d20ea4d80 vpminsw -4096(%rbp), %ymm18, %ymm25
    \\62416d40eacc vpminsw %zmm12, %zmm18, %zmm25
    \\62416d00da4c9d7f vpminub 2032(%r13,%rbx,4), %xmm18, %xmm25
    \\62310d20dacf vpminub %ymm23, %ymm30, %ymm9
    \\62616d40da8c9400200000 vpminub 8192(%rsp,%rdx,4), %zmm18, %zmm25
    \\62416d05eecc vpmaxsw %xmm12, %xmm18, %xmm25{%k5}
    \\62616d20ee8c8a21000000 vpmaxsw 33(%rdx,%rcx,4), %ymm18, %ymm25
    \\62310dc2eecf vpmaxsw %zmm23, %zmm30, %zmm9{%k2}{z}
    \\62110d06de4c8c03 vpmaxub 48(%r12,%r9,4), %xmm30, %xmm9{%k6}
    \\62616d20de08 vpmaxub (%rax), %ymm18, %ymm25
    \\62110dc6de4c8c03 vpmaxub 192(%r12,%r9,4), %zmm30, %zmm9{%k6}{z}
    \\62016d00634c8c03 vpacksswb 48(%r12,%r9,4), %xmm18, %xmm25
    \\62f16d2863cb {evex} vpacksswb %ymm3, %ymm2, %ymm1
    \\62616d40634d80 vpacksswb -8192(%rbp), %zmm18, %zmm25
    \\62416d0067cc vpackuswb %xmm12, %xmm18, %xmm25
    \\62416d20674c9d7f vpackuswb 4064(%r13,%rbx,4), %ymm18, %ymm25
    \\62310d4067cf vpackuswb %zmm23, %zmm30, %zmm9
    \\62616d00608c9400080000 vpunpcklbw 2048(%rsp,%rdx,4), %xmm18, %xmm25
    \\62416d2560cc vpunpcklbw %ymm12, %ymm18, %ymm25{%k5}
    \\62616d40608c8a41000000 vpunpcklbw 65(%rdx,%rcx,4), %zmm18, %zmm25
    \\62310d8261cf vpunpcklwd %xmm23, %xmm30, %xmm9{%k2}{z}
    \\62110d26614c8c03 vpunpcklwd 96(%r12,%r9,4), %ymm30, %ymm9{%k6}
    \\62616d406108 vpunpcklwd (%rax), %zmm18, %zmm25
    \\62110d86684c8c03 vpunpckhbw 48(%r12,%r9,4), %xmm30, %xmm9{%k6}{z}
    \\62016d20684c8c03 vpunpckhbw 96(%r12,%r9,4), %ymm18, %ymm25
    \\62f16d4868cb vpunpckhbw %zmm3, %zmm2, %zmm1
    \\62616d00694d80 vpunpckhwd -2048(%rbp), %xmm18, %xmm25
    \\62416d2069cc vpunpckhwd %ymm12, %ymm18, %ymm25
    \\62416d40694c9d7f vpunpckhwd 8128(%r13,%rbx,4), %zmm18, %zmm25
    \\62320d0000cf vpshufb %xmm23, %xmm30, %xmm9
    \\62626d20008c9400100000 vpshufb 4096(%rsp,%rdx,4), %ymm18, %ymm25
    \\62426d4500cc vpshufb %zmm12, %zmm18, %zmm25{%k5}
    \\62626d00048c8a11000000 vpmaddubsw 17(%rdx,%rcx,4), %xmm18, %xmm25
    \\62320da204cf vpmaddubsw %ymm23, %ymm30, %ymm9{%k2}{z}
    \\62120d46044c8c03 vpmaddubsw 192(%r12,%r9,4), %zmm30, %zmm9{%k6}
    \\62626d000b08 vpmulhrsw (%rax), %xmm18, %xmm25
    \\62120da60b4c8c03 vpmulhrsw 96(%r12,%r9,4), %ymm30, %ymm9{%k6}{z}
    \\62026d400b4c8c03 vpmulhrsw 192(%r12,%r9,4), %zmm18, %zmm25
    \\62f26d0838cb {evex} vpminsb %xmm3, %xmm2, %xmm1
    \\62626d20384d80 vpminsb -4096(%rbp), %ymm18, %ymm25
    \\62426d4038cc vpminsb %zmm12, %zmm18, %zmm25
    \\62426d003a4c9d7f vpminuw 2032(%r13,%rbx,4), %xmm18, %xmm25
    \\62320d203acf vpminuw %ymm23, %ymm30, %ymm9
    \\62626d403a8c9400200000 vpminuw 8192(%rsp,%rdx,4), %zmm18, %zmm25
    \\62426d053ccc vpmaxsb %xmm12, %xmm18, %xmm25{%k5}
    \\62626d203c8c8a21000000 vpmaxsb 33(%rdx,%rcx,4), %ymm18, %ymm25
    \\62320dc23ccf vpmaxsb %zmm23, %zmm30, %zmm9{%k2}{z}
    \\62120d063e4c8c03 vpmaxuw 48(%r12,%r9,4), %xmm30, %xmm9{%k6}
    \\62626d203e08 vpmaxuw (%rax), %ymm18, %ymm25
    \\62120dc63e4c8c03 vpmaxuw 192(%r12,%r9,4), %zmm30, %zmm9{%k6}{z}
    \\62026d00cf4c8c03 vgf2p8mulb 48(%r12,%r9,4), %xmm18, %xmm25
    \\62f26d28cfcb {evex} vgf2p8mulb %ymm3, %ymm2, %ymm1
    \\62626d40cf4d80 vgf2p8mulb -8192(%rbp), %zmm18, %zmm25
    \\62f16d08fecb {evex} vpaddd %xmm3, %xmm2, %xmm1
    \\62616d10fe8b00020000 vpaddd 512(%rbx){1to4}, %xmm18, %xmm25
    \\62616d20fe4d80 vpaddd -4096(%rbp), %ymm18, %ymm25
    \\62616d30fe4b7f vpaddd 508(%rbx){1to8}, %ymm18, %ymm25
    \\62616d50fe4b7f vpaddd 508(%rbx){1to16}, %zmm18, %zmm25
    \\62616d50fe0b vpaddd (%rbx){1to16}, %zmm18, %zmm25
    \\62616d00fa08 vpsubd (%rax), %xmm18, %xmm25
    \\62616d10fa8b00020000 vpsubd 512(%rbx){1to4}, %xmm18, %xmm25
    \\62110da6fa4c8c03 vpsubd 96(%r12,%r9,4), %ymm30, %ymm9{%k6}{z}
    \\62616d30fa4b7f vpsubd 508(%rbx){1to8}, %ymm18, %ymm25
    \\62416d45facc vpsubd %zmm12, %zmm18, %zmm25{%k5}
    \\62616d50fa0b vpsubd (%rbx){1to16}, %zmm18, %zmm25
    \\62616d006b8c8a11000000 vpackssdw 17(%rdx,%rcx,4), %xmm18, %xmm25
    \\62616d106b8b00020000 vpackssdw 512(%rbx){1to4}, %xmm18, %xmm25
    \\62416d206bcc vpackssdw %ymm12, %ymm18, %ymm25
    \\62616d306b4b7f vpackssdw 508(%rbx){1to8}, %ymm18, %ymm25
    \\62416d406b4c9d7f vpackssdw 8128(%r13,%rbx,4), %zmm18, %zmm25
    \\62616d506b0b vpackssdw (%rbx){1to16}, %zmm18, %zmm25
    \\62616d10628b00020000 vpunpckldq 512(%rbx){1to4}, %xmm18, %xmm25
    \\62016d20624c8c03 vpunpckldq 96(%r12,%r9,4), %ymm18, %ymm25
    \\62616d30624b7f vpunpckldq 508(%rbx){1to8}, %ymm18, %ymm25
    \\62616d50620b vpunpckldq (%rbx){1to16}, %zmm18, %zmm25
    \\62310d826acf vpunpckhdq %xmm23, %xmm30, %xmm9{%k2}{z}
    \\62616d106a8b00020000 vpunpckhdq 512(%rbx){1to4}, %xmm18, %xmm25
    \\62110d266a4c8c03 vpunpckhdq 96(%r12,%r9,4), %ymm30, %ymm9{%k6}
    \\62616d306a4b7f vpunpckhdq 508(%rbx){1to8}, %ymm18, %ymm25
    \\62310d406acf vpunpckhdq %zmm23, %zmm30, %zmm9
    \\62616d506a0b vpunpckhdq (%rbx){1to16}, %zmm18, %zmm25
    \\6261ed00d48c9400080000 vpaddq 2048(%rsp,%rdx,4), %xmm18, %xmm25
    \\6261ed10d48b00040000 vpaddq 1024(%rbx){1to2}, %xmm18, %xmm25
    \\62f1ed28d4cb {evex} vpaddq %ymm3, %ymm2, %ymm1
    \\6261ed30d44b7f vpaddq 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6261ed40d44d80 vpaddq -8192(%rbp), %zmm18, %zmm25
    \\6261ed50d40b vpaddq (%rbx){1to8}, %zmm18, %zmm25
    \\6261ed10fb4b7f vpsubq 1016(%rbx){1to2}, %xmm18, %xmm25
    \\6261ed10fb8b00040000 vpsubq 1024(%rbx){1to2}, %xmm18, %xmm25
    \\6261ed20fb08 vpsubq (%rax), %ymm18, %ymm25
    \\6261ed30fb4b7f vpsubq 1016(%rbx){1to4}, %ymm18, %ymm25
    \\62118dc6fb4c8c03 vpsubq 192(%r12,%r9,4), %zmm30, %zmm9{%k6}{z}
    \\6261ed50fb0b vpsubq (%rbx){1to8}, %zmm18, %zmm25
    \\6241ed05f4cc vpmuludq %xmm12, %xmm18, %xmm25{%k5}
    \\6261ed10f48b00040000 vpmuludq 1024(%rbx){1to2}, %xmm18, %xmm25
    \\6261ed20f48c8a21000000 vpmuludq 33(%rdx,%rcx,4), %ymm18, %ymm25
    \\6261ed30f44b7f vpmuludq 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6241ed40f4cc vpmuludq %zmm12, %zmm18, %zmm25
    \\6261ed50f40b vpmuludq (%rbx){1to8}, %zmm18, %zmm25
    \\6241ed006c4c9d7f vpunpcklqdq 2032(%r13,%rbx,4), %xmm18, %xmm25
    \\6261ed106c8b00040000 vpunpcklqdq 1024(%rbx){1to2}, %xmm18, %xmm25
    \\6261ed306c8b00040000 vpunpcklqdq 1024(%rbx){1to4}, %ymm18, %ymm25
    \\6261ed306c4b7f vpunpcklqdq 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6201ed406c4c8c03 vpunpcklqdq 192(%r12,%r9,4), %zmm18, %zmm25
    \\6261ed506c0b vpunpcklqdq (%rbx){1to8}, %zmm18, %zmm25
    \\6261ed106d0b vpunpckhqdq (%rbx){1to2}, %xmm18, %xmm25
    \\6261ed106d8b00040000 vpunpckhqdq 1024(%rbx){1to2}, %xmm18, %xmm25
    \\62318da26dcf vpunpckhqdq %ymm23, %ymm30, %ymm9{%k2}{z}
    \\6261ed306d4b7f vpunpckhqdq 1016(%rbx){1to4}, %ymm18, %ymm25
    \\62118d466d4c8c03 vpunpckhqdq 192(%r12,%r9,4), %zmm30, %zmm9{%k6}
    \\6261ed506d0b vpunpckhqdq (%rbx){1to8}, %zmm18, %zmm25
    \\62310d00dbcf vpandd %xmm23, %xmm30, %xmm9
    \\62616d10db8b00020000 vpandd 512(%rbx){1to4}, %xmm18, %xmm25
    \\62616d20db8c9400100000 vpandd 4096(%rsp,%rdx,4), %ymm18, %ymm25
    \\62616d30db4b7f vpandd 508(%rbx){1to8}, %ymm18, %ymm25
    \\62f16d48dbcb vpandd %zmm3, %zmm2, %zmm1
    \\62616d50db0b vpandd (%rbx){1to16}, %zmm18, %zmm25
    \\6261ed00db4d80 vpandq -2048(%rbp), %xmm18, %xmm25
    \\6261ed10db8b00040000 vpandq 1024(%rbx){1to2}, %xmm18, %xmm25
    \\6261ed30db4b7f vpandq 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6261ed40db08 vpandq (%rax), %zmm18, %zmm25
    \\6261ed50db0b vpandq (%rbx){1to8}, %zmm18, %zmm25
    \\62110d86df4c8c03 vpandnd 48(%r12,%r9,4), %xmm30, %xmm9{%k6}{z}
    \\62616d10df8b00020000 vpandnd 512(%rbx){1to4}, %xmm18, %xmm25
    \\62416d25dfcc vpandnd %ymm12, %ymm18, %ymm25{%k5}
    \\62616d30df4b7f vpandnd 508(%rbx){1to8}, %ymm18, %ymm25
    \\62616d40df8c8a41000000 vpandnd 65(%rdx,%rcx,4), %zmm18, %zmm25
    \\62616d50df0b vpandnd (%rbx){1to16}, %zmm18, %zmm25
    \\6241ed00dfcc vpandnq %xmm12, %xmm18, %xmm25
    \\6261ed10df8b00040000 vpandnq 1024(%rbx){1to2}, %xmm18, %xmm25
    \\6241ed20df4c9d7f vpandnq 4064(%r13,%rbx,4), %ymm18, %ymm25
    \\6261ed30df4b7f vpandnq 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6261ed50df8b00040000 vpandnq 1024(%rbx){1to8}, %zmm18, %zmm25
    \\6261ed50df0b vpandnq (%rbx){1to8}, %zmm18, %zmm25
    \\62016d00eb4c8c03 vpord 48(%r12,%r9,4), %xmm18, %xmm25
    \\62616d10eb8b00020000 vpord 512(%rbx){1to4}, %xmm18, %xmm25
    \\62616d30eb0b vpord (%rbx){1to8}, %ymm18, %ymm25
    \\62616d30eb4b7f vpord 508(%rbx){1to8}, %ymm18, %ymm25
    \\62310dc2ebcf vpord %zmm23, %zmm30, %zmm9{%k2}{z}
    \\62616d50eb0b vpord (%rbx){1to16}, %zmm18, %zmm25
    \\62118d06eb4c8c03 vporq 48(%r12,%r9,4), %xmm30, %xmm9{%k6}
    \\6261ed10eb8b00040000 vporq 1024(%rbx){1to2}, %xmm18, %xmm25
    \\62318d20ebcf vporq %ymm23, %ymm30, %ymm9
    \\6261ed30eb4b7f vporq 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6261ed40eb8c9400200000 vporq 8192(%rsp,%rdx,4), %zmm18, %zmm25
    \\6261ed50eb0b vporq (%rbx){1to8}, %zmm18, %zmm25
    \\62f16d08efcb vpxord %xmm3, %xmm2, %xmm1
    \\62616d10ef8b00020000 vpxord 512(%rbx){1to4}, %xmm18, %xmm25
    \\62616d20ef4d80 vpxord -4096(%rbp), %ymm18, %ymm25
    \\62616d30ef4b7f vpxord 508(%rbx){1to8}, %ymm18, %ymm25
    \\62616d50ef4b7f vpxord 508(%rbx){1to16}, %zmm18, %zmm25
    \\62616d50ef0b vpxord (%rbx){1to16}, %zmm18, %zmm25
    \\6261ed00ef08 vpxorq (%rax), %xmm18, %xmm25
    \\6261ed10ef8b00040000 vpxorq 1024(%rbx){1to2}, %xmm18, %xmm25
    \\62118da6ef4c8c03 vpxorq 96(%r12,%r9,4), %ymm30, %ymm9{%k6}{z}
    \\6261ed30ef4b7f vpxorq 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6241ed45efcc vpxorq %zmm12, %zmm18, %zmm25{%k5}
    \\6261ed50ef0b vpxorq (%rbx){1to8}, %zmm18, %zmm25
    \\62626d002b8c8a11000000 vpackusdw 17(%rdx,%rcx,4), %xmm18, %xmm25
    \\62626d102b8b00020000 vpackusdw 512(%rbx){1to4}, %xmm18, %xmm25
    \\62426d202bcc vpackusdw %ymm12, %ymm18, %ymm25
    \\62626d302b4b7f vpackusdw 508(%rbx){1to8}, %ymm18, %ymm25
    \\62426d402b4c9d7f vpackusdw 8128(%r13,%rbx,4), %zmm18, %zmm25
    \\62626d502b0b vpackusdw (%rbx){1to16}, %zmm18, %zmm25
    \\6262ed10288b00040000 vpmuldq 1024(%rbx){1to2}, %xmm18, %xmm25
    \\6202ed20284c8c03 vpmuldq 96(%r12,%r9,4), %ymm18, %ymm25
    \\6262ed30284b7f vpmuldq 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6262ed50280b vpmuldq (%rbx){1to8}, %zmm18, %zmm25
    \\62320d8240cf vpmulld %xmm23, %xmm30, %xmm9{%k2}{z}
    \\62626d10408b00020000 vpmulld 512(%rbx){1to4}, %xmm18, %xmm25
    \\62120d26404c8c03 vpmulld 96(%r12,%r9,4), %ymm30, %ymm9{%k6}
    \\62626d30404b7f vpmulld 508(%rbx){1to8}, %ymm18, %ymm25
    \\62320d4040cf vpmulld %zmm23, %zmm30, %zmm9
    \\62626d50400b vpmulld (%rbx){1to16}, %zmm18, %zmm25
    \\6262ed00408c9400080000 vpmullq 2048(%rsp,%rdx,4), %xmm18, %xmm25
    \\6262ed10408b00040000 vpmullq 1024(%rbx){1to2}, %xmm18, %xmm25
    \\62f2ed2840cb vpmullq %ymm3, %ymm2, %ymm1
    \\6262ed30404b7f vpmullq 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6262ed40404d80 vpmullq -8192(%rbp), %zmm18, %zmm25
    \\6262ed50400b vpmullq (%rbx){1to8}, %zmm18, %zmm25
    \\62626d10394b7f vpminsd 508(%rbx){1to4}, %xmm18, %xmm25
    \\62626d10398b00020000 vpminsd 512(%rbx){1to4}, %xmm18, %xmm25
    \\62626d203908 vpminsd (%rax), %ymm18, %ymm25
    \\62626d30394b7f vpminsd 508(%rbx){1to8}, %ymm18, %ymm25
    \\62120dc6394c8c03 vpminsd 192(%r12,%r9,4), %zmm30, %zmm9{%k6}{z}
    \\62626d50390b vpminsd (%rbx){1to16}, %zmm18, %zmm25
    \\6242ed0539cc vpminsq %xmm12, %xmm18, %xmm25{%k5}
    \\6262ed10398b00040000 vpminsq 1024(%rbx){1to2}, %xmm18, %xmm25
    \\6262ed20398c8a21000000 vpminsq 33(%rdx,%rcx,4), %ymm18, %ymm25
    \\6262ed30394b7f vpminsq 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6242ed4039cc vpminsq %zmm12, %zmm18, %zmm25
    \\6262ed50390b vpminsq (%rbx){1to8}, %zmm18, %zmm25
    \\62426d003b4c9d7f vpminud 2032(%r13,%rbx,4), %xmm18, %xmm25
    \\62626d103b8b00020000 vpminud 512(%rbx){1to4}, %xmm18, %xmm25
    \\62626d303b8b00020000 vpminud 512(%rbx){1to8}, %ymm18, %ymm25
    \\62626d303b4b7f vpminud 508(%rbx){1to8}, %ymm18, %ymm25
    \\62026d403b4c8c03 vpminud 192(%r12,%r9,4), %zmm18, %zmm25
    \\62626d503b0b vpminud (%rbx){1to16}, %zmm18, %zmm25
    \\6262ed103b0b vpminuq (%rbx){1to2}, %xmm18, %xmm25
    \\6262ed103b8b00040000 vpminuq 1024(%rbx){1to2}, %xmm18, %xmm25
    \\62328da23bcf vpminuq %ymm23, %ymm30, %ymm9{%k2}{z}
    \\6262ed303b4b7f vpminuq 1016(%rbx){1to4}, %ymm18, %ymm25
    \\62128d463b4c8c03 vpminuq 192(%r12,%r9,4), %zmm30, %zmm9{%k6}
    \\6262ed503b0b vpminuq (%rbx){1to8}, %zmm18, %zmm25
    \\62320d003dcf vpmaxsd %xmm23, %xmm30, %xmm9
    \\62626d103d8b00020000 vpmaxsd 512(%rbx){1to4}, %xmm18, %xmm25
    \\62626d203d8c9400100000 vpmaxsd 4096(%rsp,%rdx,4), %ymm18, %ymm25
    \\62626d303d4b7f vpmaxsd 508(%rbx){1to8}, %ymm18, %ymm25
    \\62f26d483dcb vpmaxsd %zmm3, %zmm2, %zmm1
    \\62626d503d0b vpmaxsd (%rbx){1to16}, %zmm18, %zmm25
    \\6262ed003d4d80 vpmaxsq -2048(%rbp), %xmm18, %xmm25
    \\6262ed103d8b00040000 vpmaxsq 1024(%rbx){1to2}, %xmm18, %xmm25
    \\6262ed303d4b7f vpmaxsq 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6262ed403d08 vpmaxsq (%rax), %zmm18, %zmm25
    \\6262ed503d0b vpmaxsq (%rbx){1to8}, %zmm18, %zmm25
    \\62120d863f4c8c03 vpmaxud 48(%r12,%r9,4), %xmm30, %xmm9{%k6}{z}
    \\62626d103f8b00020000 vpmaxud 512(%rbx){1to4}, %xmm18, %xmm25
    \\62426d253fcc vpmaxud %ymm12, %ymm18, %ymm25{%k5}
    \\62626d303f4b7f vpmaxud 508(%rbx){1to8}, %ymm18, %ymm25
    \\62626d403f8c8a41000000 vpmaxud 65(%rdx,%rcx,4), %zmm18, %zmm25
    \\62626d503f0b vpmaxud (%rbx){1to16}, %zmm18, %zmm25
    \\6242ed003fcc vpmaxuq %xmm12, %xmm18, %xmm25
    \\6262ed103f8b00040000 vpmaxuq 1024(%rbx){1to2}, %xmm18, %xmm25
    \\6242ed203f4c9d7f vpmaxuq 4064(%r13,%rbx,4), %ymm18, %ymm25
    \\6262ed303f4b7f vpmaxuq 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6262ed503f8b00040000 vpmaxuq 1024(%rbx){1to8}, %zmm18, %zmm25
    \\6262ed503f0b vpmaxuq (%rbx){1to8}, %zmm18, %zmm25
    \\62627d081c4d80 vpabsb -2048(%rbp), %xmm25
    \\62227d281cca vpabsb %ymm18, %ymm25
    \\62427d481c4c9d7f vpabsb 8128(%r13,%rbx,4), %zmm25
    \\62127d081dce vpabsw %xmm30, %xmm9
    \\62627d281d8c9400100000 vpabsw 4096(%rsp,%rdx,4), %ymm25
    \\62227d4d1dca vpabsw %zmm18, %zmm25{%k5}
    \\62f27d081eca {evex} vpabsd %xmm2, %xmm1
    \\62627d181e8b00020000 vpabsd 512(%rbx){1to4}, %xmm25
    \\62627d281e4d80 vpabsd -4096(%rbp), %ymm25
    \\62627d381e4b7f vpabsd 508(%rbx){1to8}, %ymm25
    \\62627d581e4b7f vpabsd 508(%rbx){1to16}, %zmm25
    \\62627d581e0b vpabsd (%rbx){1to16}, %zmm25
    \\6262fd081f08 vpabsq (%rax), %xmm25
    \\6262fd181f8b00040000 vpabsq 1024(%rbx){1to2}, %xmm25
    \\6212fdae1f4c8c03 vpabsq 96(%r12,%r9,4), %ymm9{%k6}{z}
    \\6262fd381f4b7f vpabsq 1016(%rbx){1to4}, %ymm25
    \\6222fd4d1fca vpabsq %zmm18, %zmm25{%k5}
    \\6262fd581f0b vpabsq (%rbx){1to8}, %zmm25
    \\62627d08c48c8a11000000 vpconflictd 17(%rdx,%rcx,4), %xmm25
    \\62627d18c48b00020000 vpconflictd 512(%rbx){1to4}, %xmm25
    \\62227d28c4ca vpconflictd %ymm18, %ymm25
    \\62627d38c44b7f vpconflictd 508(%rbx){1to8}, %ymm25
    \\62427d48c44c9d7f vpconflictd 8128(%r13,%rbx,4), %zmm25
    \\62627d58c40b vpconflictd (%rbx){1to16}, %zmm25
    \\6262fd18c48b00040000 vpconflictq 1024(%rbx){1to2}, %xmm25
    \\6202fd28c44c8c03 vpconflictq 96(%r12,%r9,4), %ymm25
    \\6262fd38c44b7f vpconflictq 1016(%rbx){1to4}, %ymm25
    \\6262fd58c40b vpconflictq (%rbx){1to8}, %zmm25
    \\62127d8a44ce vplzcntd %xmm30, %xmm9{%k2}{z}
    \\62627d18448b00020000 vplzcntd 512(%rbx){1to4}, %xmm25
    \\62127d2e444c8c03 vplzcntd 96(%r12,%r9,4), %ymm9{%k6}
    \\62627d38444b7f vplzcntd 508(%rbx){1to8}, %ymm25
    \\62127d4844ce vplzcntd %zmm30, %zmm9
    \\62627d58440b vplzcntd (%rbx){1to16}, %zmm25
    \\6262fd08448c9400080000 vplzcntq 2048(%rsp,%rdx,4), %xmm25
    \\6262fd18448b00040000 vplzcntq 1024(%rbx){1to2}, %xmm25
    \\62f2fd2844ca vplzcntq %ymm2, %ymm1
    \\6262fd38444b7f vplzcntq 1016(%rbx){1to4}, %ymm25
    \\6262fd48444d80 vplzcntq -8192(%rbp), %zmm25
    \\6262fd58440b vplzcntq (%rbx){1to8}, %zmm25
    \\62627d18554b7f vpopcntd 508(%rbx){1to4}, %xmm25
    \\62627d18558b00020000 vpopcntd 512(%rbx){1to4}, %xmm25
    \\62627d285508 vpopcntd (%rax), %ymm25
    \\62627d38554b7f vpopcntd 508(%rbx){1to8}, %ymm25
    \\62127dce554c8c03 vpopcntd 192(%r12,%r9,4), %zmm9{%k6}{z}
    \\62627d58550b vpopcntd (%rbx){1to16}, %zmm25
    \\6222fd0d55ca vpopcntq %xmm18, %xmm25{%k5}
    \\6262fd18558b00040000 vpopcntq 1024(%rbx){1to2}, %xmm25
    \\6262fd28558c8a21000000 vpopcntq 33(%rdx,%rcx,4), %ymm25
    \\6262fd38554b7f vpopcntq 1016(%rbx){1to4}, %ymm25
    \\6222fd4855ca vpopcntq %zmm18, %zmm25
    \\6262fd58550b vpopcntq (%rbx){1to8}, %zmm25
    \\62627d08548c9400080000 vpopcntb 2048(%rsp,%rdx,4), %xmm25
    \\62227d2d54ca vpopcntb %ymm18, %ymm25{%k5}
    \\62627d48548c8a41000000 vpopcntb 65(%rdx,%rcx,4), %zmm25
    \\6212fd8a54ce vpopcntw %xmm30, %xmm9{%k2}{z}
    \\6212fd2e544c8c03 vpopcntw 96(%r12,%r9,4), %ymm9{%k6}
    \\6262fd485408 vpopcntw (%rax), %zmm25
    \\62330d0025cf05 vpternlogd $5, %xmm23, %xmm30, %xmm9
    \\62636d10258b0002000007 vpternlogd $7, 512(%rbx){1to4}, %xmm18, %xmm25
    \\62636d20258c940010000007 vpternlogd $7, 4096(%rsp,%rdx,4), %ymm18, %ymm25
    \\62636d30254b7f07 vpternlogd $7, 508(%rbx){1to8}, %ymm18, %ymm25
    \\62f36d4825cb05 vpternlogd $5, %zmm3, %zmm2, %zmm1
    \\62636d50250b07 vpternlogd $7, (%rbx){1to16}, %zmm18, %zmm25
    \\6263ed00254d8007 vpternlogq $7, -2048(%rbp), %xmm18, %xmm25
    \\6263ed10258b0004000007 vpternlogq $7, 1024(%rbx){1to2}, %xmm18, %xmm25
    \\6263ed30254b7f07 vpternlogq $7, 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6263ed40250807 vpternlogq $7, (%rax), %zmm18, %zmm25
    \\6263ed50250b07 vpternlogq $7, (%rbx){1to8}, %zmm18, %zmm25
    \\62f16d00748c9400080000 vpcmpeqb 2048(%rsp,%rdx,4), %xmm18, %k1
    \\62f16d207408 vpcmpeqb (%rax), %ymm18, %k1
    \\62f16d4874cb vpcmpeqb %zmm3, %zmm2, %k1
    \\62d16d00754c9d7f vpcmpeqw 2032(%r13,%rbx,4), %xmm18, %k1
    \\62d16d2575cc vpcmpeqw %ymm12, %ymm18, %k1{%k5}
    \\62910d46754c8c03 vpcmpeqw 192(%r12,%r9,4), %zmm30, %k1{%k6}
    \\62f16d0876cb vpcmpeqd %xmm3, %xmm2, %k1
    \\62f16d10768b00020000 vpcmpeqd 512(%rbx){1to4}, %xmm18, %k1
    \\62d16d20764c9d7f vpcmpeqd 4064(%r13,%rbx,4), %ymm18, %k1
    \\62f16d30764b7f vpcmpeqd 508(%rbx){1to8}, %ymm18, %k1
    \\62f16d4876cb vpcmpeqd %zmm3, %zmm2, %k1
    \\62f16d50760b vpcmpeqd (%rbx){1to16}, %zmm18, %k1
    \\62d2ed00294c9d7f vpcmpeqq 2032(%r13,%rbx,4), %xmm18, %k1
    \\62f2ed10298b00040000 vpcmpeqq 1024(%rbx){1to2}, %xmm18, %k1
    \\62f2ed2829cb vpcmpeqq %ymm3, %ymm2, %k1
    \\62f2ed30294b7f vpcmpeqq 1016(%rbx){1to4}, %ymm18, %k1
    \\62d2ed40294c9d7f vpcmpeqq 8128(%r13,%rbx,4), %zmm18, %k1
    \\62f2ed50290b vpcmpeqq (%rbx){1to8}, %zmm18, %k1
    \\62f16d006408 vpcmpgtb (%rax), %xmm18, %k1
    \\62f16d2864cb vpcmpgtb %ymm3, %ymm2, %k1
    \\62d16d40644c9d7f vpcmpgtb 8128(%r13,%rbx,4), %zmm18, %k1
    \\62d16d0565cc vpcmpgtw %xmm12, %xmm18, %k1{%k5}
    \\62910d26654c8c03 vpcmpgtw 96(%r12,%r9,4), %ymm30, %k1{%k6}
    \\62f16d40654d80 vpcmpgtw -8192(%rbp), %zmm18, %k1
    \\62f16d0866cb vpcmpgtd %xmm3, %xmm2, %k1
    \\62f16d10668b00020000 vpcmpgtd 512(%rbx){1to4}, %xmm18, %k1
    \\62d16d20664c9d7f vpcmpgtd 4064(%r13,%rbx,4), %ymm18, %k1
    \\62f16d30664b7f vpcmpgtd 508(%rbx){1to8}, %ymm18, %k1
    \\62f16d4866cb vpcmpgtd %zmm3, %zmm2, %k1
    \\62f16d50660b vpcmpgtd (%rbx){1to16}, %zmm18, %k1
    \\62d2ed00374c9d7f vpcmpgtq 2032(%r13,%rbx,4), %xmm18, %k1
    \\62f2ed10378b00040000 vpcmpgtq 1024(%rbx){1to2}, %xmm18, %k1
    \\62f2ed2837cb vpcmpgtq %ymm3, %ymm2, %k1
    \\62f2ed30374b7f vpcmpgtq 1016(%rbx){1to4}, %ymm18, %k1
    \\62d2ed40374c9d7f vpcmpgtq 8128(%r13,%rbx,4), %zmm18, %k1
    \\62f2ed50370b vpcmpgtq (%rbx){1to8}, %zmm18, %k1
    \\62f36d083fcb05 vpcmpb $5, %xmm3, %xmm2, %k1
    \\62d36d203f4c9d7f07 vpcmpb $7, 4064(%r13,%rbx,4), %ymm18, %k1
    \\62d36d453fcc01 vpcmpb $1, %zmm12, %zmm18, %k1{%k5}
    \\62938d063f4c8c0307 vpcmpw $7, 48(%r12,%r9,4), %xmm30, %k1{%k6}
    \\62f3ed203f4d8007 vpcmpw $7, -4096(%rbp), %ymm18, %k1
    \\62b38d403fcf05 vpcmpw $5, %zmm23, %zmm30, %k1
    \\62f36d003e8c8a1100000007 vpcmpub $7, 17(%rdx,%rcx,4), %xmm18, %k1
    \\62936d203e4c8c0307 vpcmpub $7, 96(%r12,%r9,4), %ymm18, %k1
    \\62d36d403ecc05 vpcmpub $5, %zmm12, %zmm18, %k1
    \\62f3ed003e8c940008000007 vpcmpuw $7, 2048(%rsp,%rdx,4), %xmm18, %k1
    \\62f3ed203e0807 vpcmpuw $7, (%rax), %ymm18, %k1
    \\62f3ed483ecb05 vpcmpuw $5, %zmm3, %zmm2, %k1
    \\62f36d081fcb05 vpcmpd $5, %xmm3, %xmm2, %k1
    \\62f36d101f8b0002000007 vpcmpd $7, 512(%rbx){1to4}, %xmm18, %k1
    \\62d36d201f4c9d7f07 vpcmpd $7, 4064(%r13,%rbx,4), %ymm18, %k1
    \\62f36d301f4b7f07 vpcmpd $7, 508(%rbx){1to8}, %ymm18, %k1
    \\62f36d481fcb05 vpcmpd $5, %zmm3, %zmm2, %k1
    \\62f36d501f0b07 vpcmpd $7, (%rbx){1to16}, %zmm18, %k1
    \\62d3ed001f4c9d7f07 vpcmpq $7, 2032(%r13,%rbx,4), %xmm18, %k1
    \\62f3ed101f8b0004000007 vpcmpq $7, 1024(%rbx){1to2}, %xmm18, %k1
    \\62f3ed281fcb05 vpcmpq $5, %ymm3, %ymm2, %k1
    \\62f3ed301f4b7f07 vpcmpq $7, 1016(%rbx){1to4}, %ymm18, %k1
    \\62d3ed401f4c9d7f07 vpcmpq $7, 8128(%r13,%rbx,4), %zmm18, %k1
    \\62f3ed501f0b07 vpcmpq $7, (%rbx){1to8}, %zmm18, %k1
    \\62f36d081ecb05 vpcmpud $5, %xmm3, %xmm2, %k1
    \\62f36d101e8b0002000007 vpcmpud $7, 512(%rbx){1to4}, %xmm18, %k1
    \\62d36d201e4c9d7f07 vpcmpud $7, 4064(%r13,%rbx,4), %ymm18, %k1
    \\62f36d301e4b7f07 vpcmpud $7, 508(%rbx){1to8}, %ymm18, %k1
    \\62f36d481ecb05 vpcmpud $5, %zmm3, %zmm2, %k1
    \\62f36d501e0b07 vpcmpud $7, (%rbx){1to16}, %zmm18, %k1
    \\62d3ed001e4c9d7f07 vpcmpuq $7, 2032(%r13,%rbx,4), %xmm18, %k1
    \\62f3ed101e8b0004000007 vpcmpuq $7, 1024(%rbx){1to2}, %xmm18, %k1
    \\62f3ed281ecb05 vpcmpuq $5, %ymm3, %ymm2, %k1
    \\62f3ed301e4b7f07 vpcmpuq $7, 1016(%rbx){1to4}, %ymm18, %k1
    \\62d3ed401e4c9d7f07 vpcmpuq $7, 8128(%r13,%rbx,4), %zmm18, %k1
    \\62f3ed501e0b07 vpcmpuq $7, (%rbx){1to8}, %zmm18, %k1
    \\62d26d0526cc vptestmb %xmm12, %xmm18, %k1{%k5}
    \\62920d26264c8c03 vptestmb 96(%r12,%r9,4), %ymm30, %k1{%k6}
    \\62f26d40264d80 vptestmb -8192(%rbp), %zmm18, %k1
    \\62b28d0026cf vptestmw %xmm23, %xmm30, %k1
    \\62f2ed20268c8a21000000 vptestmw 33(%rdx,%rcx,4), %ymm18, %k1
    \\6292ed40264c8c03 vptestmw 192(%r12,%r9,4), %zmm18, %k1
    \\62f26d0827cb vptestmd %xmm3, %xmm2, %k1
    \\62f26d10278b00020000 vptestmd 512(%rbx){1to4}, %xmm18, %k1
    \\62d26d20274c9d7f vptestmd 4064(%r13,%rbx,4), %ymm18, %k1
    \\62f26d30274b7f vptestmd 508(%rbx){1to8}, %ymm18, %k1
    \\62f26d4827cb vptestmd %zmm3, %zmm2, %k1
    \\62f26d50270b vptestmd (%rbx){1to16}, %zmm18, %k1
    \\62d2ed00274c9d7f vptestmq 2032(%r13,%rbx,4), %xmm18, %k1
    \\62f2ed10278b00040000 vptestmq 1024(%rbx){1to2}, %xmm18, %k1
    \\62f2ed2827cb vptestmq %ymm3, %ymm2, %k1
    \\62f2ed30274b7f vptestmq 1016(%rbx){1to4}, %ymm18, %k1
    \\62d2ed40274c9d7f vptestmq 8128(%r13,%rbx,4), %zmm18, %k1
    \\62f2ed50270b vptestmq (%rbx){1to8}, %zmm18, %k1
    \\62920e06264c8c03 vptestnmb 48(%r12,%r9,4), %xmm30, %k1{%k6}
    \\62f26e20264d80 vptestnmb -4096(%rbp), %ymm18, %k1
    \\62b20e4026cf vptestnmb %zmm23, %zmm30, %k1
    \\62f2ee00268c8a11000000 vptestnmw 17(%rdx,%rcx,4), %xmm18, %k1
    \\6292ee20264c8c03 vptestnmw 96(%r12,%r9,4), %ymm18, %k1
    \\62d2ee4026cc vptestnmw %zmm12, %zmm18, %k1
    \\62f26e0827cb vptestnmd %xmm3, %xmm2, %k1
    \\62f26e10278b00020000 vptestnmd 512(%rbx){1to4}, %xmm18, %k1
    \\62d26e20274c9d7f vptestnmd 4064(%r13,%rbx,4), %ymm18, %k1
    \\62f26e30274b7f vptestnmd 508(%rbx){1to8}, %ymm18, %k1
    \\62f26e4827cb vptestnmd %zmm3, %zmm2, %k1
    \\62f26e50270b vptestnmd (%rbx){1to16}, %zmm18, %k1
    \\62d2ee00274c9d7f vptestnmq 2032(%r13,%rbx,4), %xmm18, %k1
    \\62f2ee10278b00040000 vptestnmq 1024(%rbx){1to2}, %xmm18, %k1
    \\62f2ee2827cb vptestnmq %ymm3, %ymm2, %k1
    \\62f2ee30274b7f vptestnmq 1016(%rbx){1to4}, %ymm18, %k1
    \\62d2ee40274c9d7f vptestnmq 8128(%r13,%rbx,4), %zmm18, %k1
    \\62f2ee50270b vptestnmq (%rbx){1to8}, %zmm18, %k1
    \\62926f0068448c03 vp2intersectd 48(%r12,%r9,4), %xmm18, %k1
    \\62f26f10688300020000 vp2intersectd 512(%rbx){1to4}, %xmm18, %k1
    \\62f26f30688300020000 vp2intersectd 512(%rbx){1to8}, %ymm18, %k1
    \\62f26f3068437f vp2intersectd 508(%rbx){1to8}, %ymm18, %k1
    \\62d26f4068449d7f vp2intersectd 8128(%r13,%rbx,4), %zmm18, %k1
    \\62f26f506803 vp2intersectd (%rbx){1to16}, %zmm18, %k1
    \\62d2ef0068c4 vp2intersectq %xmm12, %xmm18, %k1
    \\62f2ef10688300040000 vp2intersectq 1024(%rbx){1to2}, %xmm18, %k1
    \\62f2ef2068848a21000000 vp2intersectq 33(%rdx,%rcx,4), %ymm18, %k1
    \\62f2ef3068437f vp2intersectq 1016(%rbx){1to4}, %ymm18, %k1
    \\62f2ef406800 vp2intersectq (%rax), %zmm18, %k1
    \\62f2ef506803 vp2intersectq (%rbx){1to8}, %zmm18, %k1
    \\62f26d008f08 vpshufbitqmb (%rax), %xmm18, %k1
    \\62f26d288fcb vpshufbitqmb %ymm3, %ymm2, %k1
    \\62d26d408f4c9d7f vpshufbitqmb 8128(%r13,%rbx,4), %zmm18, %k1
    \\62616d00f68c9400080000 vpsadbw 2048(%rsp,%rdx,4), %xmm18, %xmm25
    \\62616d20f64d80 vpsadbw -4096(%rbp), %ymm18, %ymm25
    \\62616d40f608 vpsadbw (%rax), %zmm18, %zmm25
    \\62636d00420807 vdbpsadbw $7, (%rax), %xmm18, %xmm25
    \\62130da6424c8c0307 vdbpsadbw $7, 96(%r12,%r9,4), %ymm30, %ymm9{%k6}{z}
    \\62036d40424c8c0307 vdbpsadbw $7, 192(%r12,%r9,4), %zmm18, %zmm25
    \\62f16d08f1cb {evex} vpsllw %xmm3, %xmm2, %xmm1
    \\62616d20f14d80 vpsllw -2048(%rbp), %ymm18, %ymm25
    \\62416d40f1cc vpsllw %xmm12, %zmm18, %zmm25
    \\62416d00f24c9d7f vpslld 2032(%r13,%rbx,4), %xmm18, %xmm25
    \\62310d20f2cf vpslld %xmm23, %ymm30, %ymm9
    \\62616d40f28c9400080000 vpslld 2048(%rsp,%rdx,4), %zmm18, %zmm25
    \\6241ed05f3cc vpsllq %xmm12, %xmm18, %xmm25{%k5}
    \\6261ed20f38c8a11000000 vpsllq 17(%rdx,%rcx,4), %ymm18, %ymm25
    \\62318dc2f3cf vpsllq %xmm23, %zmm30, %zmm9{%k2}{z}
    \\62110d06d14c8c03 vpsrlw 48(%r12,%r9,4), %xmm30, %xmm9{%k6}
    \\62616d20d108 vpsrlw (%rax), %ymm18, %ymm25
    \\62110dc6d14c8c03 vpsrlw 48(%r12,%r9,4), %zmm30, %zmm9{%k6}{z}
    \\62016d00d24c8c03 vpsrld 48(%r12,%r9,4), %xmm18, %xmm25
    \\62f16d28d2cb {evex} vpsrld %xmm3, %ymm2, %ymm1
    \\62616d40d24d80 vpsrld -2048(%rbp), %zmm18, %zmm25
    \\6241ed00d3cc vpsrlq %xmm12, %xmm18, %xmm25
    \\6241ed20d34c9d7f vpsrlq 2032(%r13,%rbx,4), %ymm18, %ymm25
    \\62318d40d3cf vpsrlq %xmm23, %zmm30, %zmm9
    \\62616d00e18c9400080000 vpsraw 2048(%rsp,%rdx,4), %xmm18, %xmm25
    \\62416d25e1cc vpsraw %xmm12, %ymm18, %ymm25{%k5}
    \\62616d40e18c8a11000000 vpsraw 17(%rdx,%rcx,4), %zmm18, %zmm25
    \\62310d82e2cf vpsrad %xmm23, %xmm30, %xmm9{%k2}{z}
    \\62110d26e24c8c03 vpsrad 48(%r12,%r9,4), %ymm30, %ymm9{%k6}
    \\62616d40e208 vpsrad (%rax), %zmm18, %zmm25
    \\62118d86e24c8c03 vpsraq 48(%r12,%r9,4), %xmm30, %xmm9{%k6}{z}
    \\6201ed20e24c8c03 vpsraq 48(%r12,%r9,4), %ymm18, %ymm25
    \\62f1ed48e2cb vpsraq %xmm3, %zmm2, %zmm1
    \\62f1350071758007 vpsllw $7, -2048(%rbp), %xmm25
    \\62b1352071f205 vpsllw $5, %ymm18, %ymm25
    \\62d1354071749d7f07 vpsllw $7, 8128(%r13,%rbx,4), %zmm25
    \\62f1351072b30002000007 vpslld $7, 512(%rbx){1to4}, %xmm25
    \\6291352072748c0307 vpslld $7, 96(%r12,%r9,4), %ymm25
    \\62f1353072737f07 vpslld $7, 508(%rbx){1to8}, %ymm25
    \\62f13550723307 vpslld $7, (%rbx){1to16}, %zmm25
    \\6291b58a73f601 vpsllq $1, %xmm30, %xmm9{%k2}{z}
    \\62f1b51073b30004000007 vpsllq $7, 1024(%rbx){1to2}, %xmm25
    \\6291b52e73748c0307 vpsllq $7, 96(%r12,%r9,4), %ymm9{%k6}
    \\62f1b53073737f07 vpsllq $7, 1016(%rbx){1to4}, %ymm25
    \\6291b54873f605 vpsllq $5, %zmm30, %zmm9
    \\62f1b550733307 vpsllq $7, (%rbx){1to8}, %zmm25
    \\62f13500711007 vpsrlw $7, (%rax), %xmm25
    \\629135ae71548c0307 vpsrlw $7, 96(%r12,%r9,4), %ymm9{%k6}{z}
    \\6291354071548c0307 vpsrlw $7, 192(%r12,%r9,4), %zmm25
    \\62f1351072537f07 vpsrld $7, 508(%rbx){1to4}, %xmm25
    \\62f1351072930002000007 vpsrld $7, 512(%rbx){1to4}, %xmm25
    \\62f13520721007 vpsrld $7, (%rax), %ymm25
    \\62f1353072537f07 vpsrld $7, 508(%rbx){1to8}, %ymm25
    \\629135ce72548c0307 vpsrld $7, 192(%r12,%r9,4), %zmm9{%k6}{z}
    \\62f13550721307 vpsrld $7, (%rbx){1to16}, %zmm25
    \\62b1b50573d201 vpsrlq $1, %xmm18, %xmm25{%k5}
    \\62f1b51073930004000007 vpsrlq $7, 1024(%rbx){1to2}, %xmm25
    \\62f1b52073948a2100000007 vpsrlq $7, 33(%rdx,%rcx,4), %ymm25
    \\62f1b53073537f07 vpsrlq $7, 1016(%rbx){1to4}, %ymm25
    \\62b1b54073d205 vpsrlq $5, %zmm18, %zmm25
    \\62f1b550731307 vpsrlq $7, (%rbx){1to8}, %zmm25
    \\62b1350571e201 vpsraw $1, %xmm18, %xmm25{%k5}
    \\62f1352071a48a2100000007 vpsraw $7, 33(%rdx,%rcx,4), %ymm25
    \\629135ca71e601 vpsraw $1, %zmm30, %zmm9{%k2}{z}
    \\62f13510722307 vpsrad $7, (%rbx){1to4}, %xmm25
    \\62f1351072a30002000007 vpsrad $7, 512(%rbx){1to4}, %xmm25
    \\629135aa72e601 vpsrad $1, %ymm30, %ymm9{%k2}{z}
    \\62f1353072637f07 vpsrad $7, 508(%rbx){1to8}, %ymm25
    \\6291354e72648c0307 vpsrad $7, 192(%r12,%r9,4), %zmm9{%k6}
    \\62f13550722307 vpsrad $7, (%rbx){1to16}, %zmm25
    \\6291b50872e605 vpsraq $5, %xmm30, %xmm9
    \\62f1b51072a30004000007 vpsraq $7, 1024(%rbx){1to2}, %xmm25
    \\62f1b52072a4940010000007 vpsraq $7, 4096(%rsp,%rdx,4), %ymm25
    \\62f1b53072637f07 vpsraq $7, 1016(%rbx){1to4}, %ymm25
    \\62f1f54872e205 vpsraq $5, %zmm2, %zmm1
    \\62f1b550722307 vpsraq $7, (%rbx){1to8}, %zmm25
    \\62f13500724d8007 vprold $7, -2048(%rbp), %xmm25
    \\62f13510728b0002000007 vprold $7, 512(%rbx){1to4}, %xmm25
    \\62f13530724b7f07 vprold $7, 508(%rbx){1to8}, %ymm25
    \\62f13540720807 vprold $7, (%rax), %zmm25
    \\62f13550720b07 vprold $7, (%rbx){1to16}, %zmm25
    \\6291b58e724c8c0307 vprolq $7, 48(%r12,%r9,4), %xmm9{%k6}{z}
    \\62f1b510728b0004000007 vprolq $7, 1024(%rbx){1to2}, %xmm25
    \\62b1b52572ca01 vprolq $1, %ymm18, %ymm25{%k5}
    \\62f1b530724b7f07 vprolq $7, 1016(%rbx){1to4}, %ymm25
    \\62f1b540728c8a4100000007 vprolq $7, 65(%rdx,%rcx,4), %zmm25
    \\62f1b550720b07 vprolq $7, (%rbx){1to8}, %zmm25
    \\62b1350072c205 vprord $5, %xmm18, %xmm25
    \\62f1351072830002000007 vprord $7, 512(%rbx){1to4}, %xmm25
    \\62d1352072449d7f07 vprord $7, 4064(%r13,%rbx,4), %ymm25
    \\62f1353072437f07 vprord $7, 508(%rbx){1to8}, %ymm25
    \\62f1355072830002000007 vprord $7, 512(%rbx){1to16}, %zmm25
    \\62f13550720307 vprord $7, (%rbx){1to16}, %zmm25
    \\6291b50072448c0307 vprorq $7, 48(%r12,%r9,4), %xmm25
    \\62f1b51072830004000007 vprorq $7, 1024(%rbx){1to2}, %xmm25
    \\62f1b530720307 vprorq $7, (%rbx){1to4}, %ymm25
    \\62f1b53072437f07 vprorq $7, 1016(%rbx){1to4}, %ymm25
    \\6291b5ca72c601 vprorq $1, %zmm30, %zmm9{%k2}{z}
    \\62f1b550720307 vprorq $7, (%rbx){1to8}, %zmm25
    \\62f1350073bc940008000007 vpslldq $7, 2048(%rsp,%rdx,4), %xmm25
    \\62f13520737d8007 vpslldq $7, -4096(%rbp), %ymm25
    \\62f13540733807 vpslldq $7, (%rax), %zmm25
    \\62b1350073da05 vpsrldq $5, %xmm18, %xmm25
    \\62f13520739c8a2100000007 vpsrldq $7, 33(%rdx,%rcx,4), %ymm25
    \\62d13540735c9d7f07 vpsrldq $7, 8128(%r13,%rbx,4), %zmm25
    \\62626d001508 vprolvd (%rax), %xmm18, %xmm25
    \\62626d10158b00020000 vprolvd 512(%rbx){1to4}, %xmm18, %xmm25
    \\62120da6154c8c03 vprolvd 96(%r12,%r9,4), %ymm30, %ymm9{%k6}{z}
    \\62626d30154b7f vprolvd 508(%rbx){1to8}, %ymm18, %ymm25
    \\62426d4515cc vprolvd %zmm12, %zmm18, %zmm25{%k5}
    \\62626d50150b vprolvd (%rbx){1to16}, %zmm18, %zmm25
    \\6262ed00158c8a11000000 vprolvq 17(%rdx,%rcx,4), %xmm18, %xmm25
    \\6262ed10158b00040000 vprolvq 1024(%rbx){1to2}, %xmm18, %xmm25
    \\6242ed2015cc vprolvq %ymm12, %ymm18, %ymm25
    \\6262ed30154b7f vprolvq 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6242ed40154c9d7f vprolvq 8128(%r13,%rbx,4), %zmm18, %zmm25
    \\6262ed50150b vprolvq (%rbx){1to8}, %zmm18, %zmm25
    \\62626d10148b00020000 vprorvd 512(%rbx){1to4}, %xmm18, %xmm25
    \\62026d20144c8c03 vprorvd 96(%r12,%r9,4), %ymm18, %ymm25
    \\62626d30144b7f vprorvd 508(%rbx){1to8}, %ymm18, %ymm25
    \\62626d50140b vprorvd (%rbx){1to16}, %zmm18, %zmm25
    \\62328d8214cf vprorvq %xmm23, %xmm30, %xmm9{%k2}{z}
    \\6262ed10148b00040000 vprorvq 1024(%rbx){1to2}, %xmm18, %xmm25
    \\62128d26144c8c03 vprorvq 96(%r12,%r9,4), %ymm30, %ymm9{%k6}
    \\6262ed30144b7f vprorvq 1016(%rbx){1to4}, %ymm18, %ymm25
    \\62328d4014cf vprorvq %zmm23, %zmm30, %zmm9
    \\6262ed50140b vprorvq (%rbx){1to8}, %zmm18, %zmm25
    \\62626d00478c9400080000 vpsllvd 2048(%rsp,%rdx,4), %xmm18, %xmm25
    \\62626d10478b00020000 vpsllvd 512(%rbx){1to4}, %xmm18, %xmm25
    \\62f26d2847cb {evex} vpsllvd %ymm3, %ymm2, %ymm1
    \\62626d30474b7f vpsllvd 508(%rbx){1to8}, %ymm18, %ymm25
    \\62626d40474d80 vpsllvd -8192(%rbp), %zmm18, %zmm25
    \\62626d50470b vpsllvd (%rbx){1to16}, %zmm18, %zmm25
    \\6262ed10474b7f vpsllvq 1016(%rbx){1to2}, %xmm18, %xmm25
    \\6262ed10478b00040000 vpsllvq 1024(%rbx){1to2}, %xmm18, %xmm25
    \\6262ed204708 vpsllvq (%rax), %ymm18, %ymm25
    \\6262ed30474b7f vpsllvq 1016(%rbx){1to4}, %ymm18, %ymm25
    \\62128dc6474c8c03 vpsllvq 192(%r12,%r9,4), %zmm30, %zmm9{%k6}{z}
    \\6262ed50470b vpsllvq (%rbx){1to8}, %zmm18, %zmm25
    \\62426d0545cc vpsrlvd %xmm12, %xmm18, %xmm25{%k5}
    \\62626d10458b00020000 vpsrlvd 512(%rbx){1to4}, %xmm18, %xmm25
    \\62626d20458c8a21000000 vpsrlvd 33(%rdx,%rcx,4), %ymm18, %ymm25
    \\62626d30454b7f vpsrlvd 508(%rbx){1to8}, %ymm18, %ymm25
    \\62426d4045cc vpsrlvd %zmm12, %zmm18, %zmm25
    \\62626d50450b vpsrlvd (%rbx){1to16}, %zmm18, %zmm25
    \\6242ed00454c9d7f vpsrlvq 2032(%r13,%rbx,4), %xmm18, %xmm25
    \\6262ed10458b00040000 vpsrlvq 1024(%rbx){1to2}, %xmm18, %xmm25
    \\6262ed30458b00040000 vpsrlvq 1024(%rbx){1to4}, %ymm18, %ymm25
    \\6262ed30454b7f vpsrlvq 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6202ed40454c8c03 vpsrlvq 192(%r12,%r9,4), %zmm18, %zmm25
    \\6262ed50450b vpsrlvq (%rbx){1to8}, %zmm18, %zmm25
    \\62626d10460b vpsravd (%rbx){1to4}, %xmm18, %xmm25
    \\62626d10468b00020000 vpsravd 512(%rbx){1to4}, %xmm18, %xmm25
    \\62320da246cf vpsravd %ymm23, %ymm30, %ymm9{%k2}{z}
    \\62626d30464b7f vpsravd 508(%rbx){1to8}, %ymm18, %ymm25
    \\62120d46464c8c03 vpsravd 192(%r12,%r9,4), %zmm30, %zmm9{%k6}
    \\62626d50460b vpsravd (%rbx){1to16}, %zmm18, %zmm25
    \\62328d0046cf vpsravq %xmm23, %xmm30, %xmm9
    \\6262ed10468b00040000 vpsravq 1024(%rbx){1to2}, %xmm18, %xmm25
    \\6262ed20468c9400100000 vpsravq 4096(%rsp,%rdx,4), %ymm18, %ymm25
    \\6262ed30464b7f vpsravq 1016(%rbx){1to4}, %ymm18, %ymm25
    \\62f2ed4846cb vpsravq %zmm3, %zmm2, %zmm1
    \\6262ed50460b vpsravq (%rbx){1to8}, %zmm18, %zmm25
    \\62128d86124c8c03 vpsllvw 48(%r12,%r9,4), %xmm30, %xmm9{%k6}{z}
    \\6202ed20124c8c03 vpsllvw 96(%r12,%r9,4), %ymm18, %ymm25
    \\62f2ed4812cb vpsllvw %zmm3, %zmm2, %zmm1
    \\6262ed00104d80 vpsrlvw -2048(%rbp), %xmm18, %xmm25
    \\6242ed2010cc vpsrlvw %ymm12, %ymm18, %ymm25
    \\6242ed40104c9d7f vpsrlvw 8128(%r13,%rbx,4), %zmm18, %zmm25
    \\62328d0011cf vpsravw %xmm23, %xmm30, %xmm9
    \\6262ed20118c9400100000 vpsravw 4096(%rsp,%rdx,4), %ymm18, %ymm25
    \\6242ed4511cc vpsravw %zmm12, %zmm18, %zmm25{%k5}
    \\6263ed00708c8a1100000007 vpshldw $7, 17(%rdx,%rcx,4), %xmm18, %xmm25
    \\62338da270cf01 vpshldw $1, %ymm23, %ymm30, %ymm9{%k2}{z}
    \\62138d46704c8c0307 vpshldw $7, 192(%r12,%r9,4), %zmm30, %zmm9{%k6}
    \\62130d06714c8c0307 vpshldd $7, 48(%r12,%r9,4), %xmm30, %xmm9{%k6}
    \\62636d10718b0002000007 vpshldd $7, 512(%rbx){1to4}, %xmm18, %xmm25
    \\62330d2071cf05 vpshldd $5, %ymm23, %ymm30, %ymm9
    \\62636d30714b7f07 vpshldd $7, 508(%rbx){1to8}, %ymm18, %ymm25
    \\62636d40718c940020000007 vpshldd $7, 8192(%rsp,%rdx,4), %zmm18, %zmm25
    \\62636d50710b07 vpshldd $7, (%rbx){1to16}, %zmm18, %zmm25
    \\62f3ed0871cb05 vpshldq $5, %xmm3, %xmm2, %xmm1
    \\6263ed10718b0004000007 vpshldq $7, 1024(%rbx){1to2}, %xmm18, %xmm25
    \\6263ed20714d8007 vpshldq $7, -4096(%rbp), %ymm18, %ymm25
    \\6263ed30714b7f07 vpshldq $7, 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6263ed50714b7f07 vpshldq $7, 1016(%rbx){1to8}, %zmm18, %zmm25
    \\6263ed50710b07 vpshldq $7, (%rbx){1to8}, %zmm18, %zmm25
    \\6242ed00704c9d7f vpshldvw 2032(%r13,%rbx,4), %xmm18, %xmm25
    \\62328d2070cf vpshldvw %ymm23, %ymm30, %ymm9
    \\6262ed40708c9400200000 vpshldvw 8192(%rsp,%rdx,4), %zmm18, %zmm25
    \\62626d00718c8a11000000 vpshldvd 17(%rdx,%rcx,4), %xmm18, %xmm25
    \\62626d10718b00020000 vpshldvd 512(%rbx){1to4}, %xmm18, %xmm25
    \\62426d2071cc vpshldvd %ymm12, %ymm18, %ymm25
    \\62626d30714b7f vpshldvd 508(%rbx){1to8}, %ymm18, %ymm25
    \\62426d40714c9d7f vpshldvd 8128(%r13,%rbx,4), %zmm18, %zmm25
    \\62626d50710b vpshldvd (%rbx){1to16}, %zmm18, %zmm25
    \\6262ed10718b00040000 vpshldvq 1024(%rbx){1to2}, %xmm18, %xmm25
    \\6202ed20714c8c03 vpshldvq 96(%r12,%r9,4), %ymm18, %ymm25
    \\6262ed30714b7f vpshldvq 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6262ed50710b vpshldvq (%rbx){1to8}, %zmm18, %zmm25
    \\6203ed00724c8c0307 vpshrdw $7, 48(%r12,%r9,4), %xmm18, %xmm25
    \\62f3ed2872cb05 vpshrdw $5, %ymm3, %ymm2, %ymm1
    \\6263ed40724d8007 vpshrdw $7, -8192(%rbp), %zmm18, %zmm25
    \\62636d00738c940008000007 vpshrdd $7, 2048(%rsp,%rdx,4), %xmm18, %xmm25
    \\62636d10738b0002000007 vpshrdd $7, 512(%rbx){1to4}, %xmm18, %xmm25
    \\62f36d2873cb05 vpshrdd $5, %ymm3, %ymm2, %ymm1
    \\62636d30734b7f07 vpshrdd $7, 508(%rbx){1to8}, %ymm18, %ymm25
    \\62636d40734d8007 vpshrdd $7, -8192(%rbp), %zmm18, %zmm25
    \\62636d50730b07 vpshrdd $7, (%rbx){1to16}, %zmm18, %zmm25
    \\6263ed10734b7f07 vpshrdq $7, 1016(%rbx){1to2}, %xmm18, %xmm25
    \\6263ed10738b0004000007 vpshrdq $7, 1024(%rbx){1to2}, %xmm18, %xmm25
    \\6263ed20730807 vpshrdq $7, (%rax), %ymm18, %ymm25
    \\6263ed30734b7f07 vpshrdq $7, 1016(%rbx){1to4}, %ymm18, %ymm25
    \\62138dc6734c8c0307 vpshrdq $7, 192(%r12,%r9,4), %zmm30, %zmm9{%k6}{z}
    \\6263ed50730b07 vpshrdq $7, (%rbx){1to8}, %zmm18, %zmm25
    \\62328d8272cf vpshrdvw %xmm23, %xmm30, %xmm9{%k2}{z}
    \\62128d26724c8c03 vpshrdvw 96(%r12,%r9,4), %ymm30, %ymm9{%k6}
    \\6262ed407208 vpshrdvw (%rax), %zmm18, %zmm25
    \\62426d00734c9d7f vpshrdvd 2032(%r13,%rbx,4), %xmm18, %xmm25
    \\62626d10738b00020000 vpshrdvd 512(%rbx){1to4}, %xmm18, %xmm25
    \\62626d30738b00020000 vpshrdvd 512(%rbx){1to8}, %ymm18, %ymm25
    \\62626d30734b7f vpshrdvd 508(%rbx){1to8}, %ymm18, %ymm25
    \\62026d40734c8c03 vpshrdvd 192(%r12,%r9,4), %zmm18, %zmm25
    \\62626d50730b vpshrdvd (%rbx){1to16}, %zmm18, %zmm25
    \\6262ed10730b vpshrdvq (%rbx){1to2}, %xmm18, %xmm25
    \\6262ed10738b00040000 vpshrdvq 1024(%rbx){1to2}, %xmm18, %xmm25
    \\62328da273cf vpshrdvq %ymm23, %ymm30, %ymm9{%k2}{z}
    \\6262ed30734b7f vpshrdvq 1016(%rbx){1to4}, %ymm18, %ymm25
    \\62128d46734c8c03 vpshrdvq 192(%r12,%r9,4), %zmm30, %zmm9{%k6}
    \\6262ed50730b vpshrdvq (%rbx){1to8}, %zmm18, %zmm25
    \\62127d0820ce vpmovsxbw %xmm30, %xmm9
    \\62627d28208c9400080000 vpmovsxbw 2048(%rsp,%rdx,4), %ymm25
    \\62227d4d20ca vpmovsxbw %ymm18, %zmm25{%k5}
    \\62627d08308c8a09000000 vpmovzxbw 9(%rdx,%rcx,4), %xmm25
    \\62127daa30ce vpmovzxbw %xmm30, %ymm9{%k2}{z}
    \\62127d4e304c8c03 vpmovzxbw 96(%r12,%r9,4), %zmm9{%k6}
    \\62427e8a30f1 vpmovwb %xmm30, %xmm9{%k2}{z}
    \\62027e2e30748c03 vpmovwb %ymm30, 48(%r12,%r9,4){%k6}
    \\62827e4830548c03 vpmovwb %zmm18, 96(%r12,%r9,4)
    \\62827e0820d1 vpmovswb %xmm18, %xmm25
    \\62c27e2820549d7f vpmovswb %ymm18, 2032(%r13,%rbx,4)
    \\62827e4d20d1 vpmovswb %zmm18, %ymm25{%k5}
    \\62e27e0810948a09000000 vpmovuswb %xmm18, 9(%rdx,%rcx,4)
    \\62e27e281010 vpmovuswb %ymm18, (%rax)
    \\62f27e4810d1 vpmovuswb %zmm2, %ymm1
    \\62227d0d21ca vpmovsxbd %xmm18, %xmm25{%k5}
    \\62627d28218c8a09000000 vpmovsxbd 9(%rdx,%rcx,4), %ymm25
    \\62127dca21ce vpmovsxbd %xmm30, %zmm9{%k2}{z}
    \\62127d0e314c8c03 vpmovzxbd 12(%r12,%r9,4), %xmm9{%k6}
    \\62627d283108 vpmovzxbd (%rax), %ymm25
    \\62127dce314c8c03 vpmovzxbd 48(%r12,%r9,4), %zmm9{%k6}{z}
    \\62827e0831d1 vpmovdb %xmm18, %xmm25
    \\62c27e2831549d7f vpmovdb %ymm18, 1016(%r13,%rbx,4)
    \\62827e4d31d1 vpmovdb %zmm18, %xmm25{%k5}
    \\62e27e0821948a05000000 vpmovsdb %xmm18, 5(%rdx,%rcx,4)
    \\62e27e282110 vpmovsdb %ymm18, (%rax)
    \\62f27e4821d1 vpmovsdb %zmm2, %xmm1
    \\62e27e08115580 vpmovusdb %xmm18, -512(%rbp)
    \\62427e2811f1 vpmovusdb %ymm30, %xmm9
    \\62e27e4811949400080000 vpmovusdb %zmm18, 2048(%rsp,%rdx,4)
    \\62127d8a22ce vpmovsxbq %xmm30, %xmm9{%k2}{z}
    \\62127d2e224c8c03 vpmovsxbq 12(%r12,%r9,4), %ymm9{%k6}
    \\62627d482208 vpmovsxbq (%rax), %zmm25
    \\62127d8e324c8c03 vpmovzxbq 6(%r12,%r9,4), %xmm9{%k6}{z}
    \\62027d28324c8c03 vpmovzxbq 12(%r12,%r9,4), %ymm25
    \\62f27d4832ca vpmovzxbq %xmm2, %zmm1
    \\62e27e0832948a03000000 vpmovqb %xmm18, 3(%rdx,%rcx,4)
    \\62e27e283210 vpmovqb %ymm18, (%rax)
    \\62f27e4832d1 vpmovqb %zmm2, %xmm1
    \\62e27e08225580 vpmovsqb %xmm18, -256(%rbp)
    \\62427e2822f1 vpmovsqb %ymm30, %xmm9
    \\62e27e4822949400040000 vpmovsqb %zmm18, 1024(%rsp,%rdx,4)
    \\62427e8a12f1 vpmovusqb %xmm30, %xmm9{%k2}{z}
    \\62027e2e12748c03 vpmovusqb %ymm30, 12(%r12,%r9,4){%k6}
    \\62827e4812548c03 vpmovusqb %zmm18, 24(%r12,%r9,4)
    \\62627d082308 vpmovsxwd (%rax), %xmm25
    \\62127dae234c8c03 vpmovsxwd 48(%r12,%r9,4), %ymm9{%k6}{z}
    \\62027d48234c8c03 vpmovsxwd 96(%r12,%r9,4), %zmm25
    \\62f27d0833ca {evex} vpmovzxwd %xmm2, %xmm1
    \\62627d28334d80 vpmovzxwd -2048(%rbp), %ymm25
    \\62227d4833ca vpmovzxwd %ymm18, %zmm25
    \\62e27e08335580 vpmovdw %xmm18, -1024(%rbp)
    \\62427e2833f1 vpmovdw %ymm30, %xmm9
    \\62e27e4833949400100000 vpmovdw %zmm18, 4096(%rsp,%rdx,4)
    \\62427e8a23f1 vpmovsdw %xmm30, %xmm9{%k2}{z}
    \\62027e2e23748c03 vpmovsdw %ymm30, 48(%r12,%r9,4){%k6}
    \\62827e4823548c03 vpmovsdw %zmm18, 96(%r12,%r9,4)
    \\62827e0813d1 vpmovusdw %xmm18, %xmm25
    \\62c27e2813549d7f vpmovusdw %ymm18, 2032(%r13,%rbx,4)
    \\62827e4d13d1 vpmovusdw %zmm18, %ymm25{%k5}
    \\62027d08244c8c03 vpmovsxwq 12(%r12,%r9,4), %xmm25
    \\62f27d2824ca {evex} vpmovsxwq %xmm2, %ymm1
    \\62627d48244d80 vpmovsxwq -2048(%rbp), %zmm25
    \\62227d0834ca vpmovzxwq %xmm18, %xmm25
    \\62427d28344c9d7f vpmovzxwq 1016(%r13,%rbx,4), %ymm25
    \\62127d4834ce vpmovzxwq %xmm30, %zmm9
    \\62427e8a34f1 vpmovqw %xmm30, %xmm9{%k2}{z}
    \\62027e2e34748c03 vpmovqw %ymm30, 24(%r12,%r9,4){%k6}
    \\62827e4834548c03 vpmovqw %zmm18, 48(%r12,%r9,4)
    \\62827e0824d1 vpmovsqw %xmm18, %xmm25
    \\62c27e2824549d7f vpmovsqw %ymm18, 1016(%r13,%rbx,4)
    \\62827e4d24d1 vpmovsqw %zmm18, %xmm25{%k5}
    \\62e27e0814948a05000000 vpmovusqw %xmm18, 5(%rdx,%rcx,4)
    \\62e27e281410 vpmovusqw %ymm18, (%rax)
    \\62f27e4814d1 vpmovusqw %zmm2, %xmm1
    \\62627d08254d80 vpmovsxdq -1024(%rbp), %xmm25
    \\62227d2825ca vpmovsxdq %xmm18, %ymm25
    \\62427d48254c9d7f vpmovsxdq 4064(%r13,%rbx,4), %zmm25
    \\62127d0835ce vpmovzxdq %xmm30, %xmm9
    \\62627d28358c9400080000 vpmovzxdq 2048(%rsp,%rdx,4), %ymm25
    \\62227d4d35ca vpmovzxdq %ymm18, %zmm25{%k5}
    \\62827e0835d1 vpmovqd %xmm18, %xmm25
    \\62c27e2835549d7f vpmovqd %ymm18, 2032(%r13,%rbx,4)
    \\62827e4d35d1 vpmovqd %zmm18, %ymm25{%k5}
    \\62e27e0825948a09000000 vpmovsqd %xmm18, 9(%rdx,%rcx,4)
    \\62e27e282510 vpmovsqd %ymm18, (%rax)
    \\62f27e4825d1 vpmovsqd %zmm2, %ymm1
    \\62e27e08155580 vpmovusqd %xmm18, -1024(%rbp)
    \\62427e2815f1 vpmovusqd %ymm30, %xmm9
    \\62e27e4815949400100000 vpmovusqd %zmm18, 4096(%rsp,%rdx,4)
    \\62627e0828ca vpmovm2b %k2, %xmm25
    \\62727e2828ce vpmovm2b %k6, %ymm9
    \\62f27e4828ca vpmovm2b %k2, %zmm1
    \\62b27e0829ca vpmovb2m %xmm18, %k1
    \\62927e2829ce vpmovb2m %ymm30, %k1
    \\62f27e4829ca vpmovb2m %zmm2, %k1
    \\6262fe0828ca vpmovm2w %k2, %xmm25
    \\6272fe2828ce vpmovm2w %k6, %ymm9
    \\62f2fe4828ca vpmovm2w %k2, %zmm1
    \\62b2fe0829ca vpmovw2m %xmm18, %k1
    \\6292fe2829ce vpmovw2m %ymm30, %k1
    \\62f2fe4829ca vpmovw2m %zmm2, %k1
    \\62627e0838ca vpmovm2d %k2, %xmm25
    \\62727e2838ce vpmovm2d %k6, %ymm9
    \\62f27e4838ca vpmovm2d %k2, %zmm1
    \\62b27e0839ca vpmovd2m %xmm18, %k1
    \\62927e2839ce vpmovd2m %ymm30, %k1
    \\62f27e4839ca vpmovd2m %zmm2, %k1
    \\6262fe0838ca vpmovm2q %k2, %xmm25
    \\6272fe2838ce vpmovm2q %k6, %ymm9
    \\62f2fe4838ca vpmovm2q %k2, %zmm1
    \\62b2fe0839ca vpmovq2m %xmm18, %k1
    \\6292fe2839ce vpmovq2m %ymm30, %k1
    \\62f2fe4839ca vpmovq2m %zmm2, %k1
    \\62f26d0850cb vpdpbusd %xmm3, %xmm2, %xmm1
    \\62626d10508b00020000 vpdpbusd 512(%rbx){1to4}, %xmm18, %xmm25
    \\62626d20504d80 vpdpbusd -4096(%rbp), %ymm18, %ymm25
    \\62626d30504b7f vpdpbusd 508(%rbx){1to8}, %ymm18, %ymm25
    \\62626d50504b7f vpdpbusd 508(%rbx){1to16}, %zmm18, %zmm25
    \\62626d50500b vpdpbusd (%rbx){1to16}, %zmm18, %zmm25
    \\62626d005108 vpdpbusds (%rax), %xmm18, %xmm25
    \\62626d10518b00020000 vpdpbusds 512(%rbx){1to4}, %xmm18, %xmm25
    \\62120da6514c8c03 vpdpbusds 96(%r12,%r9,4), %ymm30, %ymm9{%k6}{z}
    \\62626d30514b7f vpdpbusds 508(%rbx){1to8}, %ymm18, %ymm25
    \\62426d4551cc vpdpbusds %zmm12, %zmm18, %zmm25{%k5}
    \\62626d50510b vpdpbusds (%rbx){1to16}, %zmm18, %zmm25
    \\62626d00528c8a11000000 vpdpwssd 17(%rdx,%rcx,4), %xmm18, %xmm25
    \\62626d10528b00020000 vpdpwssd 512(%rbx){1to4}, %xmm18, %xmm25
    \\62426d2052cc vpdpwssd %ymm12, %ymm18, %ymm25
    \\62626d30524b7f vpdpwssd 508(%rbx){1to8}, %ymm18, %ymm25
    \\62426d40524c9d7f vpdpwssd 8128(%r13,%rbx,4), %zmm18, %zmm25
    \\62626d50520b vpdpwssd (%rbx){1to16}, %zmm18, %zmm25
    \\62626d10538b00020000 vpdpwssds 512(%rbx){1to4}, %xmm18, %xmm25
    \\62026d20534c8c03 vpdpwssds 96(%r12,%r9,4), %ymm18, %ymm25
    \\62626d30534b7f vpdpwssds 508(%rbx){1to8}, %ymm18, %ymm25
    \\62626d50530b vpdpwssds (%rbx){1to16}, %zmm18, %zmm25
    \\62328d82b4cf vpmadd52luq %xmm23, %xmm30, %xmm9{%k2}{z}
    \\6262ed10b48b00040000 vpmadd52luq 1024(%rbx){1to2}, %xmm18, %xmm25
    \\62128d26b44c8c03 vpmadd52luq 96(%r12,%r9,4), %ymm30, %ymm9{%k6}
    \\6262ed30b44b7f vpmadd52luq 1016(%rbx){1to4}, %ymm18, %ymm25
    \\62328d40b4cf vpmadd52luq %zmm23, %zmm30, %zmm9
    \\6262ed50b40b vpmadd52luq (%rbx){1to8}, %zmm18, %zmm25
    \\6262ed00b58c9400080000 vpmadd52huq 2048(%rsp,%rdx,4), %xmm18, %xmm25
    \\6262ed10b58b00040000 vpmadd52huq 1024(%rbx){1to2}, %xmm18, %xmm25
    \\62f2ed28b5cb vpmadd52huq %ymm3, %ymm2, %ymm1
    \\6262ed30b54b7f vpmadd52huq 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6262ed40b54d80 vpmadd52huq -8192(%rbp), %zmm18, %zmm25
    \\6262ed50b50b vpmadd52huq (%rbx){1to8}, %zmm18, %zmm25
    \\6262ed10834b7f vpmultishiftqb 1016(%rbx){1to2}, %xmm18, %xmm25
    \\6262ed10838b00040000 vpmultishiftqb 1024(%rbx){1to2}, %xmm18, %xmm25
    \\6262ed208308 vpmultishiftqb (%rax), %ymm18, %ymm25
    \\6262ed30834b7f vpmultishiftqb 1016(%rbx){1to4}, %ymm18, %ymm25
    \\62128dc6834c8c03 vpmultishiftqb 192(%r12,%r9,4), %zmm30, %zmm9{%k6}{z}
    \\6262ed50830b vpmultishiftqb (%rbx){1to8}, %zmm18, %zmm25
    \\6243ed05cecc01 vgf2p8affineqb $1, %xmm12, %xmm18, %xmm25{%k5}
    \\6263ed10ce8b0004000007 vgf2p8affineqb $7, 1024(%rbx){1to2}, %xmm18, %xmm25
    \\6263ed20ce8c8a2100000007 vgf2p8affineqb $7, 33(%rdx,%rcx,4), %ymm18, %ymm25
    \\6263ed30ce4b7f07 vgf2p8affineqb $7, 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6243ed40cecc05 vgf2p8affineqb $5, %zmm12, %zmm18, %zmm25
    \\6263ed50ce0b07 vgf2p8affineqb $7, (%rbx){1to8}, %zmm18, %zmm25
    \\6243ed00cf4c9d7f07 vgf2p8affineinvqb $7, 2032(%r13,%rbx,4), %xmm18, %xmm25
    \\6263ed10cf8b0004000007 vgf2p8affineinvqb $7, 1024(%rbx){1to2}, %xmm18, %xmm25
    \\6263ed30cf8b0004000007 vgf2p8affineinvqb $7, 1024(%rbx){1to4}, %ymm18, %ymm25
    \\6263ed30cf4b7f07 vgf2p8affineinvqb $7, 1016(%rbx){1to4}, %ymm18, %ymm25
    \\6203ed40cf4c8c0307 vgf2p8affineinvqb $7, 192(%r12,%r9,4), %zmm18, %zmm25
    \\6263ed50cf0b07 vgf2p8affineinvqb $7, (%rbx){1to8}, %zmm18, %zmm25
    \\62026d00dc4c8c03 vaesenc 48(%r12,%r9,4), %xmm18, %xmm25
    \\62320d20dccf vaesenc %ymm23, %ymm30, %ymm9
    \\62f26d48dccb vaesenc %zmm3, %zmm2, %zmm1
    \\62626d00dd8c9400080000 vaesenclast 2048(%rsp,%rdx,4), %xmm18, %xmm25
    \\62626d20dd4d80 vaesenclast -4096(%rbp), %ymm18, %ymm25
    \\62626d40dd08 vaesenclast (%rax), %zmm18, %zmm25
    \\62426d00decc vaesdec %xmm12, %xmm18, %xmm25
    \\62626d20de8c8a21000000 vaesdec 33(%rdx,%rcx,4), %ymm18, %ymm25
    \\62426d40de4c9d7f vaesdec 8128(%r13,%rbx,4), %zmm18, %zmm25
    \\62026d00df4c8c03 vaesdeclast 48(%r12,%r9,4), %xmm18, %xmm25
    \\62320d20dfcf vaesdeclast %ymm23, %ymm30, %ymm9
    \\62f26d48dfcb vaesdeclast %zmm3, %zmm2, %zmm1
    \\62636d00448c940008000007 vpclmulqdq $7, 2048(%rsp,%rdx,4), %xmm18, %xmm25
    \\62636d20444d8007 vpclmulqdq $7, -4096(%rbp), %ymm18, %ymm25
    \\62636d40440807 vpclmulqdq $7, (%rax), %zmm18, %zmm25
    \\62627d03900c88 vpgatherdd (%rax,%xmm17,4), %xmm25{%k3}
    \\62627d23900c88 vpgatherdd (%rax,%ymm17,4), %ymm25{%k3}
    \\62627d43900c88 vpgatherdd (%rax,%zmm17,4), %zmm25{%k3}
    \\62e27d03a01488 vpscatterdd %xmm18, (%rax,%xmm17,4){%k3}
    \\62e27d23a01488 vpscatterdd %ymm18, (%rax,%ymm17,4){%k3}
    \\62e27d43a01488 vpscatterdd %zmm18, (%rax,%zmm17,4){%k3}
    \\6262fd03900c88 vpgatherdq (%rax,%xmm17,4), %xmm25{%k3}
    \\6262fd23900c88 vpgatherdq (%rax,%xmm17,4), %ymm25{%k3}
    \\6262fd43900c88 vpgatherdq (%rax,%ymm17,4), %zmm25{%k3}
    \\62e2fd03a01488 vpscatterdq %xmm18, (%rax,%xmm17,4){%k3}
    \\62e2fd23a01488 vpscatterdq %ymm18, (%rax,%xmm17,4){%k3}
    \\62e2fd43a01488 vpscatterdq %zmm18, (%rax,%ymm17,4){%k3}
    \\62627d03910c88 vpgatherqd (%rax,%xmm17,4), %xmm25{%k3}
    \\62627d23910c88 vpgatherqd (%rax,%ymm17,4), %xmm25{%k3}
    \\62627d43910c88 vpgatherqd (%rax,%zmm17,4), %ymm25{%k3}
    \\62e27d03a11488 vpscatterqd %xmm18, (%rax,%xmm17,4){%k3}
    \\62e27d23a11488 vpscatterqd %xmm18, (%rax,%ymm17,4){%k3}
    \\62e27d43a11488 vpscatterqd %ymm18, (%rax,%zmm17,4){%k3}
    \\6262fd03910c88 vpgatherqq (%rax,%xmm17,4), %xmm25{%k3}
    \\6262fd23910c88 vpgatherqq (%rax,%ymm17,4), %ymm25{%k3}
    \\6262fd43910c88 vpgatherqq (%rax,%zmm17,4), %zmm25{%k3}
    \\62e2fd03a11488 vpscatterqq %xmm18, (%rax,%xmm17,4){%k3}
    \\62e2fd23a11488 vpscatterqq %ymm18, (%rax,%ymm17,4){%k3}
    \\62e2fd43a11488 vpscatterqq %zmm18, (%rax,%zmm17,4){%k3}
    \\62627d03920c88 vgatherdps (%rax,%xmm17,4), %xmm25{%k3}
    \\62627d23920c88 vgatherdps (%rax,%ymm17,4), %ymm25{%k3}
    \\62627d43920c88 vgatherdps (%rax,%zmm17,4), %zmm25{%k3}
    \\62e27d03a21488 vscatterdps %xmm18, (%rax,%xmm17,4){%k3}
    \\62e27d23a21488 vscatterdps %ymm18, (%rax,%ymm17,4){%k3}
    \\62e27d43a21488 vscatterdps %zmm18, (%rax,%zmm17,4){%k3}
    \\6262fd03920c88 vgatherdpd (%rax,%xmm17,4), %xmm25{%k3}
    \\6262fd23920c88 vgatherdpd (%rax,%xmm17,4), %ymm25{%k3}
    \\6262fd43920c88 vgatherdpd (%rax,%ymm17,4), %zmm25{%k3}
    \\62e2fd03a21488 vscatterdpd %xmm18, (%rax,%xmm17,4){%k3}
    \\62e2fd23a21488 vscatterdpd %ymm18, (%rax,%xmm17,4){%k3}
    \\62e2fd43a21488 vscatterdpd %zmm18, (%rax,%ymm17,4){%k3}
    \\62627d03930c88 vgatherqps (%rax,%xmm17,4), %xmm25{%k3}
    \\62627d23930c88 vgatherqps (%rax,%ymm17,4), %xmm25{%k3}
    \\62627d43930c88 vgatherqps (%rax,%zmm17,4), %ymm25{%k3}
    \\62e27d03a31488 vscatterqps %xmm18, (%rax,%xmm17,4){%k3}
    \\62e27d23a31488 vscatterqps %xmm18, (%rax,%ymm17,4){%k3}
    \\62e27d43a31488 vscatterqps %ymm18, (%rax,%zmm17,4){%k3}
    \\6262fd03930c88 vgatherqpd (%rax,%xmm17,4), %xmm25{%k3}
    \\6262fd23930c88 vgatherqpd (%rax,%ymm17,4), %ymm25{%k3}
    \\6262fd43930c88 vgatherqpd (%rax,%zmm17,4), %zmm25{%k3}
    \\62e2fd03a31488 vscatterqpd %xmm18, (%rax,%xmm17,4){%k3}
    \\62e2fd23a31488 vscatterqpd %ymm18, (%rax,%ymm17,4){%k3}
    \\62e2fd43a31488 vscatterqpd %zmm18, (%rax,%zmm17,4){%k3}
    \\62627d58c84b7f vexp2ps 508(%rbx){1to16}, %zmm25
    \\6222fd18c8ca vexp2pd {sae}, %zmm18, %zmm25
    \\6262fd58c88b00040000 vexp2pd 1024(%rbx){1to8}, %zmm25
    \\62127d4eca4c8c03 vrcp28ps 192(%r12,%r9,4), %zmm9{%k6}
    \\62227d18caca vrcp28ps {sae}, %zmm18, %zmm25
    \\6212fd48cace vrcp28pd %zmm30, %zmm9
    \\6262fd58ca0b vrcp28pd (%rbx){1to8}, %zmm25
    \\62f26d08cbcb vrcp28ss %xmm3, %xmm2, %xmm1
    \\62426d10cbcc vrcp28ss {sae}, %xmm12, %xmm18, %xmm25
    \\6202ed00cb4c8c03 vrcp28sd 24(%r12,%r9,4), %xmm18, %xmm25
    \\6242ed10cbcc vrcp28sd {sae}, %xmm12, %xmm18, %xmm25
    \\62627d48cc08 vrsqrt28ps (%rax), %zmm25
    \\62227d18ccca vrsqrt28ps {sae}, %zmm18, %zmm25
    \\6212fdcecc4c8c03 vrsqrt28pd 192(%r12,%r9,4), %zmm9{%k6}{z}
    \\6262fd58cc0b vrsqrt28pd (%rbx){1to8}, %zmm25
    \\62f26d08cdcb vrsqrt28ss %xmm3, %xmm2, %xmm1
    \\62426d10cdcc vrsqrt28ss {sae}, %xmm12, %xmm18, %xmm25
    \\6202ed00cd4c8c03 vrsqrt28sd 24(%r12,%r9,4), %xmm18, %xmm25
    \\6242ed10cdcc vrsqrt28sd {sae}, %xmm12, %xmm18, %xmm25
    \\62f27d43c60c88 vgatherpf0dps (%rax,%zmm17,4){%k3}
    \\62f2fd43c60c88 vgatherpf0dpd (%rax,%ymm17,4){%k3}
    \\62f27d43c70c88 vgatherpf0qps (%rax,%zmm17,4){%k3}
    \\62f2fd43c70c88 vgatherpf0qpd (%rax,%zmm17,4){%k3}
    \\62f27d43c61488 vgatherpf1dps (%rax,%zmm17,4){%k3}
    \\62f2fd43c61488 vgatherpf1dpd (%rax,%ymm17,4){%k3}
    \\62f27d43c71488 vgatherpf1qps (%rax,%zmm17,4){%k3}
    \\62f2fd43c71488 vgatherpf1qpd (%rax,%zmm17,4){%k3}
    \\62f27d43c62c88 vscatterpf0dps (%rax,%zmm17,4){%k3}
    \\62f2fd43c62c88 vscatterpf0dpd (%rax,%ymm17,4){%k3}
    \\62f27d43c72c88 vscatterpf0qps (%rax,%zmm17,4){%k3}
    \\62f2fd43c72c88 vscatterpf0qpd (%rax,%zmm17,4){%k3}
    \\62f27d43c63488 vscatterpf1dps (%rax,%zmm17,4){%k3}
    \\62f2fd43c63488 vscatterpf1dpd (%rax,%ymm17,4){%k3}
    \\62f27d43c73488 vscatterpf1qps (%rax,%zmm17,4){%k3}
    \\62f2fd43c73488 vscatterpf1qpd (%rax,%zmm17,4){%k3}
    \\62626f409a8c9400080000 v4fmaddps 2048(%rsp,%rdx,4), %zmm18, %zmm25
    \\62426f009b4c9d7f v4fmaddss 2032(%r13,%rbx,4), %xmm18, %xmm25
    \\62626f40aa4d80 v4fnmaddps -2048(%rbp), %zmm18, %zmm25
    \\62026f00ab4c8c03 v4fnmaddss 48(%r12,%r9,4), %xmm18, %xmm25
    \\62626f405208 vp4dpwssd (%rax), %zmm18, %zmm25
    \\62120fc6534c8c03 vp4dpwssds 48(%r12,%r9,4), %zmm30, %zmm9{%k6}{z}
    \\62056d00584c8c03 vaddbf16 48(%r12,%r9,4), %xmm18, %xmm25
    \\62656d10580b vaddbf16 (%rbx){1to8}, %xmm18, %xmm25
    \\62656d30580b vaddbf16 (%rbx){1to16}, %ymm18, %ymm25
    \\62656d30588b00010000 vaddbf16 256(%rbx){1to16}, %ymm18, %ymm25
    \\62350dc258cf vaddbf16 %zmm23, %zmm30, %zmm9{%k2}{z}
    \\62656d50584b7f vaddbf16 254(%rbx){1to32}, %zmm18, %zmm25
    \\62150d06594c8c03 vmulbf16 48(%r12,%r9,4), %xmm30, %xmm9{%k6}
    \\62656d10590b vmulbf16 (%rbx){1to8}, %xmm18, %xmm25
    \\62350d2059cf vmulbf16 %ymm23, %ymm30, %ymm9
    \\62656d30598b00010000 vmulbf16 256(%rbx){1to16}, %ymm18, %ymm25
    \\62656d40598c9400200000 vmulbf16 8192(%rsp,%rdx,4), %zmm18, %zmm25
    \\62656d50594b7f vmulbf16 254(%rbx){1to32}, %zmm18, %zmm25
    \\62f56d085ccb vsubbf16 %xmm3, %xmm2, %xmm1
    \\62656d105c0b vsubbf16 (%rbx){1to8}, %xmm18, %xmm25
    \\62656d205c4d80 vsubbf16 -4096(%rbp), %ymm18, %ymm25
    \\62656d305c8b00010000 vsubbf16 256(%rbx){1to16}, %ymm18, %ymm25
    \\62656d505c4b7f vsubbf16 254(%rbx){1to32}, %zmm18, %zmm25
    \\62656d005e08 vdivbf16 (%rax), %xmm18, %xmm25
    \\62656d105e0b vdivbf16 (%rbx){1to8}, %xmm18, %xmm25
    \\62150da65e4c8c03 vdivbf16 96(%r12,%r9,4), %ymm30, %ymm9{%k6}{z}
    \\62656d305e8b00010000 vdivbf16 256(%rbx){1to16}, %ymm18, %ymm25
    \\62456d455ecc vdivbf16 %zmm12, %zmm18, %zmm25{%k5}
    \\62656d505e4b7f vdivbf16 254(%rbx){1to32}, %zmm18, %zmm25
    \\62656d005d8c8a11000000 vminbf16 17(%rdx,%rcx,4), %xmm18, %xmm25
    \\62656d105d0b vminbf16 (%rbx){1to8}, %xmm18, %xmm25
    \\62456d205dcc vminbf16 %ymm12, %ymm18, %ymm25
    \\62656d305d8b00010000 vminbf16 256(%rbx){1to16}, %ymm18, %ymm25
    \\62456d405d4c9d7f vminbf16 8128(%r13,%rbx,4), %zmm18, %zmm25
    \\62656d505d4b7f vminbf16 254(%rbx){1to32}, %zmm18, %zmm25
    \\62656d105f8b00010000 vmaxbf16 256(%rbx){1to8}, %xmm18, %xmm25
    \\62656d105f0b vmaxbf16 (%rbx){1to8}, %xmm18, %xmm25
    \\62056d205f4c8c03 vmaxbf16 96(%r12,%r9,4), %ymm18, %ymm25
    \\62656d305f8b00010000 vmaxbf16 256(%rbx){1to16}, %ymm18, %ymm25
    \\62656d505f0b vmaxbf16 (%rbx){1to32}, %zmm18, %zmm25
    \\62656d505f4b7f vmaxbf16 254(%rbx){1to32}, %zmm18, %zmm25
    \\62157d8a51ce vsqrtbf16 %xmm30, %xmm9{%k2}{z}
    \\62657d18510b vsqrtbf16 (%rbx){1to8}, %xmm25
    \\62157d2e514c8c03 vsqrtbf16 96(%r12,%r9,4), %ymm9{%k6}
    \\62657d38518b00010000 vsqrtbf16 256(%rbx){1to16}, %ymm25
    \\62157d4851ce vsqrtbf16 %zmm30, %zmm9
    \\62657d58514b7f vsqrtbf16 254(%rbx){1to32}, %zmm25
    \\62666c002c8c9400080000 vscalefbf16 2048(%rsp,%rdx,4), %xmm18, %xmm25
    \\62666c102c0b vscalefbf16 (%rbx){1to8}, %xmm18, %xmm25
    \\62f66c282ccb vscalefbf16 %ymm3, %ymm2, %ymm1
    \\62666c302c8b00010000 vscalefbf16 256(%rbx){1to16}, %ymm18, %ymm25
    \\62666c402c4d80 vscalefbf16 -8192(%rbp), %zmm18, %zmm25
    \\62666c502c4b7f vscalefbf16 254(%rbx){1to32}, %zmm18, %zmm25
    \\62667c18424b7f vgetexpbf16 254(%rbx){1to8}, %xmm25
    \\62667c18420b vgetexpbf16 (%rbx){1to8}, %xmm25
    \\62667c284208 vgetexpbf16 (%rax), %ymm25
    \\62667c38428b00010000 vgetexpbf16 256(%rbx){1to16}, %ymm25
    \\62167cce424c8c03 vgetexpbf16 192(%r12,%r9,4), %zmm9{%k6}{z}
    \\62667c58424b7f vgetexpbf16 254(%rbx){1to32}, %zmm25
    \\62267c0d4cca vrcpbf16 %xmm18, %xmm25{%k5}
    \\62667c184c0b vrcpbf16 (%rbx){1to8}, %xmm25
    \\62667c284c8c8a21000000 vrcpbf16 33(%rdx,%rcx,4), %ymm25
    \\62667c384c8b00010000 vrcpbf16 256(%rbx){1to16}, %ymm25
    \\62267c484cca vrcpbf16 %zmm18, %zmm25
    \\62667c584c4b7f vrcpbf16 254(%rbx){1to32}, %zmm25
    \\62467c084e4c9d7f vrsqrtbf16 2032(%r13,%rbx,4), %xmm25
    \\62667c184e0b vrsqrtbf16 (%rbx){1to8}, %xmm25
    \\62667c384e8b00010000 vrsqrtbf16 256(%rbx){1to16}, %ymm25
    \\62067c484e4c8c03 vrsqrtbf16 192(%r12,%r9,4), %zmm25
    \\62667c584e4b7f vrsqrtbf16 254(%rbx){1to32}, %zmm25
    \\62f57d082fca vcomisbf16 %xmm2, %xmm1
    \\62137f8a26ce01 vgetmantbf16 $1, %xmm30, %xmm9{%k2}{z}
    \\62637f18268b0001000007 vgetmantbf16 $7, 256(%rbx){1to8}, %xmm25
    \\62137f2e264c8c0307 vgetmantbf16 $7, 96(%r12,%r9,4), %ymm9{%k6}
    \\62637f38264b7f07 vgetmantbf16 $7, 254(%rbx){1to16}, %ymm25
    \\62137f4826ce05 vgetmantbf16 $5, %zmm30, %zmm9
    \\62637f58260b07 vgetmantbf16 $7, (%rbx){1to32}, %zmm25
    \\62637f08568c940008000007 vreducebf16 $7, 2048(%rsp,%rdx,4), %xmm25
    \\62637f18568b0001000007 vreducebf16 $7, 256(%rbx){1to8}, %xmm25
    \\62f37f2856ca05 vreducebf16 $5, %ymm2, %ymm1
    \\62637f38564b7f07 vreducebf16 $7, 254(%rbx){1to16}, %ymm25
    \\62637f48564d8007 vreducebf16 $7, -8192(%rbp), %zmm25
    \\62637f58560b07 vreducebf16 $7, (%rbx){1to32}, %zmm25
    \\62637f18084b7f07 vrndscalebf16 $7, 254(%rbx){1to8}, %xmm25
    \\62637f18088b0001000007 vrndscalebf16 $7, 256(%rbx){1to8}, %xmm25
    \\62637f28080807 vrndscalebf16 $7, (%rax), %ymm25
    \\62637f38084b7f07 vrndscalebf16 $7, 254(%rbx){1to16}, %ymm25
    \\62137fce084c8c0307 vrndscalebf16 $7, 192(%r12,%r9,4), %zmm9{%k6}{z}
    \\62637f58080b07 vrndscalebf16 $7, (%rbx){1to32}, %zmm25
    \\62d37f08664c9d7f07 vfpclassbf16x $7, 2032(%r13,%rbx,4), %k1
    \\62f37f18668b0001000007 vfpclassbf16x $7, 256(%rbx){1to8}, %k1
    \\62f37f2866ca05 vfpclassbf16 $5, %ymm2, %k1
    \\62f37f38664b7f07 vfpclassbf16y $7, 254(%rbx){1to16}, %k1
    \\62d37f48664c9d7f07 vfpclassbf16z $7, 8128(%r13,%rbx,4), %k1
    \\62f37f58660b07 vfpclassbf16z $7, (%rbx){1to32}, %k1
    \\62f36f08c2cb05 vcmpbf16 $5, %xmm3, %xmm2, %k1
    \\62f36f10c28b0001000007 vcmpbf16 $7, 256(%rbx){1to8}, %xmm18, %k1
    \\62d36f20c24c9d7f07 vcmpbf16 $7, 4064(%r13,%rbx,4), %ymm18, %k1
    \\62f36f30c24b7f07 vcmpbf16 $7, 254(%rbx){1to16}, %ymm18, %k1
    \\62f36f48c2cb05 vcmpbf16 $5, %zmm3, %zmm2, %k1
    \\62f36f50c20b07 vcmpbf16 $7, (%rbx){1to32}, %zmm18, %k1
    \\62666c10980b vfmadd132bf16 (%rbx){1to8}, %xmm18, %xmm25
    \\62666c10988b00010000 vfmadd132bf16 256(%rbx){1to8}, %xmm18, %xmm25
    \\62360ca298cf vfmadd132bf16 %ymm23, %ymm30, %ymm9{%k2}{z}
    \\62666c30984b7f vfmadd132bf16 254(%rbx){1to16}, %ymm18, %ymm25
    \\62160c46984c8c03 vfmadd132bf16 192(%r12,%r9,4), %zmm30, %zmm9{%k6}
    \\62666c50980b vfmadd132bf16 (%rbx){1to32}, %zmm18, %zmm25
    \\62360c009acf vfmsub132bf16 %xmm23, %xmm30, %xmm9
    \\62666c109a8b00010000 vfmsub132bf16 256(%rbx){1to8}, %xmm18, %xmm25
    \\62666c209a8c9400100000 vfmsub132bf16 4096(%rsp,%rdx,4), %ymm18, %ymm25
    \\62666c309a4b7f vfmsub132bf16 254(%rbx){1to16}, %ymm18, %ymm25
    \\62f66c489acb vfmsub132bf16 %zmm3, %zmm2, %zmm1
    \\62666c509a0b vfmsub132bf16 (%rbx){1to32}, %zmm18, %zmm25
    \\62666c009c4d80 vfnmadd132bf16 -2048(%rbp), %xmm18, %xmm25
    \\62666c109c8b00010000 vfnmadd132bf16 256(%rbx){1to8}, %xmm18, %xmm25
    \\62666c309c4b7f vfnmadd132bf16 254(%rbx){1to16}, %ymm18, %ymm25
    \\62666c409c08 vfnmadd132bf16 (%rax), %zmm18, %zmm25
    \\62666c509c0b vfnmadd132bf16 (%rbx){1to32}, %zmm18, %zmm25
    \\62160c869e4c8c03 vfnmsub132bf16 48(%r12,%r9,4), %xmm30, %xmm9{%k6}{z}
    \\62666c109e8b00010000 vfnmsub132bf16 256(%rbx){1to8}, %xmm18, %xmm25
    \\62466c259ecc vfnmsub132bf16 %ymm12, %ymm18, %ymm25{%k5}
    \\62666c309e4b7f vfnmsub132bf16 254(%rbx){1to16}, %ymm18, %ymm25
    \\62666c409e8c8a41000000 vfnmsub132bf16 65(%rdx,%rcx,4), %zmm18, %zmm25
    \\62666c509e0b vfnmsub132bf16 (%rbx){1to32}, %zmm18, %zmm25
    \\62466c00a8cc vfmadd213bf16 %xmm12, %xmm18, %xmm25
    \\62666c10a88b00010000 vfmadd213bf16 256(%rbx){1to8}, %xmm18, %xmm25
    \\62466c20a84c9d7f vfmadd213bf16 4064(%r13,%rbx,4), %ymm18, %ymm25
    \\62666c30a84b7f vfmadd213bf16 254(%rbx){1to16}, %ymm18, %ymm25
    \\62666c50a88b00010000 vfmadd213bf16 256(%rbx){1to32}, %zmm18, %zmm25
    \\62666c50a80b vfmadd213bf16 (%rbx){1to32}, %zmm18, %zmm25
    \\62066c00aa4c8c03 vfmsub213bf16 48(%r12,%r9,4), %xmm18, %xmm25
    \\62666c10aa8b00010000 vfmsub213bf16 256(%rbx){1to8}, %xmm18, %xmm25
    \\62666c30aa0b vfmsub213bf16 (%rbx){1to16}, %ymm18, %ymm25
    \\62666c30aa4b7f vfmsub213bf16 254(%rbx){1to16}, %ymm18, %ymm25
    \\62360cc2aacf vfmsub213bf16 %zmm23, %zmm30, %zmm9{%k2}{z}
    \\62666c50aa0b vfmsub213bf16 (%rbx){1to32}, %zmm18, %zmm25
    \\62160c06ac4c8c03 vfnmadd213bf16 48(%r12,%r9,4), %xmm30, %xmm9{%k6}
    \\62666c10ac8b00010000 vfnmadd213bf16 256(%rbx){1to8}, %xmm18, %xmm25
    \\62360c20accf vfnmadd213bf16 %ymm23, %ymm30, %ymm9
    \\62666c30ac4b7f vfnmadd213bf16 254(%rbx){1to16}, %ymm18, %ymm25
    \\62666c40ac8c9400200000 vfnmadd213bf16 8192(%rsp,%rdx,4), %zmm18, %zmm25
    \\62666c50ac0b vfnmadd213bf16 (%rbx){1to32}, %zmm18, %zmm25
    \\62f66c08aecb vfnmsub213bf16 %xmm3, %xmm2, %xmm1
    \\62666c10ae8b00010000 vfnmsub213bf16 256(%rbx){1to8}, %xmm18, %xmm25
    \\62666c20ae4d80 vfnmsub213bf16 -4096(%rbp), %ymm18, %ymm25
    \\62666c30ae4b7f vfnmsub213bf16 254(%rbx){1to16}, %ymm18, %ymm25
    \\62666c50ae4b7f vfnmsub213bf16 254(%rbx){1to32}, %zmm18, %zmm25
    \\62666c50ae0b vfnmsub213bf16 (%rbx){1to32}, %zmm18, %zmm25
    \\62666c00b808 vfmadd231bf16 (%rax), %xmm18, %xmm25
    \\62666c10b88b00010000 vfmadd231bf16 256(%rbx){1to8}, %xmm18, %xmm25
    \\62160ca6b84c8c03 vfmadd231bf16 96(%r12,%r9,4), %ymm30, %ymm9{%k6}{z}
    \\62666c30b84b7f vfmadd231bf16 254(%rbx){1to16}, %ymm18, %ymm25
    \\62466c45b8cc vfmadd231bf16 %zmm12, %zmm18, %zmm25{%k5}
    \\62666c50b80b vfmadd231bf16 (%rbx){1to32}, %zmm18, %zmm25
    \\62666c00ba8c8a11000000 vfmsub231bf16 17(%rdx,%rcx,4), %xmm18, %xmm25
    \\62666c10ba8b00010000 vfmsub231bf16 256(%rbx){1to8}, %xmm18, %xmm25
    \\62466c20bacc vfmsub231bf16 %ymm12, %ymm18, %ymm25
    \\62666c30ba4b7f vfmsub231bf16 254(%rbx){1to16}, %ymm18, %ymm25
    \\62466c40ba4c9d7f vfmsub231bf16 8128(%r13,%rbx,4), %zmm18, %zmm25
    \\62666c50ba0b vfmsub231bf16 (%rbx){1to32}, %zmm18, %zmm25
    \\62666c10bc8b00010000 vfnmadd231bf16 256(%rbx){1to8}, %xmm18, %xmm25
    \\62066c20bc4c8c03 vfnmadd231bf16 96(%r12,%r9,4), %ymm18, %ymm25
    \\62666c30bc4b7f vfnmadd231bf16 254(%rbx){1to16}, %ymm18, %ymm25
    \\62666c50bc0b vfnmadd231bf16 (%rbx){1to32}, %zmm18, %zmm25
    \\62360c82becf vfnmsub231bf16 %xmm23, %xmm30, %xmm9{%k2}{z}
    \\62666c10be8b00010000 vfnmsub231bf16 256(%rbx){1to8}, %xmm18, %xmm25
    \\62160c26be4c8c03 vfnmsub231bf16 96(%r12,%r9,4), %ymm30, %ymm9{%k6}
    \\62666c30be4b7f vfnmsub231bf16 254(%rbx){1to16}, %ymm18, %ymm25
    \\62360c40becf vfnmsub231bf16 %zmm23, %zmm30, %zmm9
    \\62666c50be0b vfnmsub231bf16 (%rbx){1to32}, %zmm18, %zmm25
    \\62636d00528c940008000007 vminmaxps $7, 2048(%rsp,%rdx,4), %xmm18, %xmm25
    \\62636d10528b0002000007 vminmaxps $7, 512(%rbx){1to4}, %xmm18, %xmm25
    \\62f36d2852cb05 vminmaxps $5, %ymm3, %ymm2, %ymm1
    \\62636d30524b7f07 vminmaxps $7, 508(%rbx){1to8}, %ymm18, %ymm25
    \\62636d50524b7f07 vminmaxps $7, 508(%rbx){1to16}, %zmm18, %zmm25
    \\62636d50520b07 vminmaxps $7, (%rbx){1to16}, %zmm18, %zmm25
    \\6263ed10524b7f07 vminmaxpd $7, 1016(%rbx){1to2}, %xmm18, %xmm25
    \\6263ed10528b0004000007 vminmaxpd $7, 1024(%rbx){1to2}, %xmm18, %xmm25
    \\6263ed20520807 vminmaxpd $7, (%rax), %ymm18, %ymm25
    \\6263ed30524b7f07 vminmaxpd $7, 1016(%rbx){1to4}, %ymm18, %ymm25
    \\62338d4052cf05 vminmaxpd $5, %zmm23, %zmm30, %zmm9
    \\6243ed1052cc01 vminmaxpd $1, {sae}, %zmm12, %zmm18, %zmm25
    \\62036d00534c8c0307 vminmaxss $7, 12(%r12,%r9,4), %xmm18, %xmm25
    \\62436d1053cc01 vminmaxss $1, {sae}, %xmm12, %xmm18, %xmm25
    \\62f3ed0853cb05 vminmaxsd $5, %xmm3, %xmm2, %xmm1
    \\6243ed1053cc01 vminmaxsd $1, {sae}, %xmm12, %xmm18, %xmm25
    \\62436c0052cc05 vminmaxph $5, %xmm12, %xmm18, %xmm25
    \\62636c10520b07 vminmaxph $7, (%rbx){1to8}, %xmm18, %xmm25
    \\62436c20524c9d7f07 vminmaxph $7, 4064(%r13,%rbx,4), %ymm18, %ymm25
    \\62636c30528b0001000007 vminmaxph $7, 256(%rbx){1to16}, %ymm18, %ymm25
    \\62436c4552cc01 vminmaxph $1, %zmm12, %zmm18, %zmm25{%k5}
    \\62636c50520b07 vminmaxph $7, (%rbx){1to32}, %zmm18, %zmm25
    \\62f36c0853cb05 vminmaxsh $5, %xmm3, %xmm2, %xmm1
    \\62436c1053cc01 vminmaxsh $1, {sae}, %xmm12, %xmm18, %xmm25
    \\62636f10520b07 vminmaxbf16 $7, (%rbx){1to8}, %xmm18, %xmm25
    \\62636f10528b0001000007 vminmaxbf16 $7, 256(%rbx){1to8}, %xmm18, %xmm25
    \\62330fa252cf01 vminmaxbf16 $1, %ymm23, %ymm30, %ymm9{%k2}{z}
    \\62636f30524b7f07 vminmaxbf16 $7, 254(%rbx){1to16}, %ymm18, %ymm25
    \\62130f46524c8c0307 vminmaxbf16 $7, 192(%r12,%r9,4), %zmm30, %zmm9{%k6}
    \\62636f50520b07 vminmaxbf16 $7, (%rbx){1to32}, %zmm18, %zmm25
    \\62617e082f08 vcomxss (%rax), %xmm25
    \\62217e182fca vcomxss {sae}, %xmm18, %xmm25
    \\6221ff082fca vcomxsd %xmm18, %xmm25
    \\6221ff182fca vcomxsd {sae}, %xmm18, %xmm25
    \\62657e082f8c9400010000 vcomxsh 256(%rsp,%rdx,4), %xmm25
    \\62257e182fca vcomxsh {sae}, %xmm18, %xmm25
    \\62017e082e4c8c03 vucomxss 12(%r12,%r9,4), %xmm25
    \\62217e182eca vucomxss {sae}, %xmm18, %xmm25
    \\6211ff082ece vucomxsd %xmm30, %xmm9
    \\6221ff182eca vucomxsd {sae}, %xmm18, %xmm25
    \\62657e082e8c8a03000000 vucomxsh 3(%rdx,%rcx,4), %xmm25
    \\62257e182eca vucomxsh {sae}, %xmm18, %xmm25
    \\62157d8e684c8c03 vcvttps2ibs 48(%r12,%r9,4), %xmm9{%k6}{z}
    \\62657d18688b00020000 vcvttps2ibs 512(%rbx){1to4}, %xmm25
    \\62257d2d68ca vcvttps2ibs %ymm18, %ymm25{%k5}
    \\62657d38684b7f vcvttps2ibs 508(%rbx){1to8}, %ymm25
    \\62457d48684c9d7f vcvttps2ibs 8128(%r13,%rbx,4), %zmm25
    \\62657d58684b7f vcvttps2ibs 508(%rbx){1to16}, %zmm25
    \\62257d0869ca vcvtps2ibs %xmm18, %xmm25
    \\62657d18698b00020000 vcvtps2ibs 512(%rbx){1to4}, %xmm25
    \\62457d28694c9d7f vcvtps2ibs 4064(%r13,%rbx,4), %ymm25
    \\62657d38694b7f vcvtps2ibs 508(%rbx){1to8}, %ymm25
    \\62657d48694d80 vcvtps2ibs -8192(%rbp), %zmm25
    \\62257d5869ca vcvtps2ibs {ru-sae}, %zmm18, %zmm25
    \\62057d086a4c8c03 vcvttps2iubs 48(%r12,%r9,4), %xmm25
    \\62657d186a8b00020000 vcvttps2iubs 512(%rbx){1to4}, %xmm25
    \\62657d386a0b vcvttps2iubs (%rbx){1to8}, %ymm25
    \\62657d386a4b7f vcvttps2iubs 508(%rbx){1to8}, %ymm25
    \\62f57d486aca vcvttps2iubs %zmm2, %zmm1
    \\62257d186aca vcvttps2iubs {sae}, %zmm18, %zmm25
    \\62157d0e6b4c8c03 vcvtps2iubs 48(%r12,%r9,4), %xmm9{%k6}
    \\62657d186b8b00020000 vcvtps2iubs 512(%rbx){1to4}, %xmm25
    \\62157d286bce vcvtps2iubs %ymm30, %ymm9
    \\62657d386b4b7f vcvtps2iubs 508(%rbx){1to8}, %ymm25
    \\62657d486b8c9400200000 vcvtps2iubs 8192(%rsp,%rdx,4), %zmm25
    \\62657d586b0b vcvtps2iubs (%rbx){1to16}, %zmm25
    \\62f57c0868ca vcvttph2ibs %xmm2, %xmm1
    \\62657c18688b00010000 vcvttph2ibs 256(%rbx){1to8}, %xmm25
    \\62657c28684d80 vcvttph2ibs -4096(%rbp), %ymm25
    \\62657c38684b7f vcvttph2ibs 254(%rbx){1to16}, %ymm25
    \\62657c48684d80 vcvttph2ibs -8192(%rbp), %zmm25
    \\62657c58684b7f vcvttph2ibs 254(%rbx){1to32}, %zmm25
    \\62657c086908 vcvtph2ibs (%rax), %xmm25
    \\62657c18698b00010000 vcvtph2ibs 256(%rbx){1to8}, %xmm25
    \\62157cae694c8c03 vcvtph2ibs 96(%r12,%r9,4), %ymm9{%k6}{z}
    \\62657c38694b7f vcvtph2ibs 254(%rbx){1to16}, %ymm25
    \\62157c4e694c8c03 vcvtph2ibs 192(%r12,%r9,4), %zmm9{%k6}
    \\62657c58698b00010000 vcvtph2ibs 256(%rbx){1to32}, %zmm25
    \\62657c086a8c8a11000000 vcvttph2iubs 17(%rdx,%rcx,4), %xmm25
    \\62657c186a8b00010000 vcvttph2iubs 256(%rbx){1to8}, %xmm25
    \\62257c286aca vcvttph2iubs %ymm18, %ymm25
    \\62657c386a4b7f vcvttph2iubs 254(%rbx){1to16}, %ymm25
    \\62657c586a8b00010000 vcvttph2iubs 256(%rbx){1to32}, %zmm25
    \\62257c186aca vcvttph2iubs {sae}, %zmm18, %zmm25
    \\62657c186b8b00010000 vcvtph2iubs 256(%rbx){1to8}, %xmm25
    \\62057c286b4c8c03 vcvtph2iubs 96(%r12,%r9,4), %ymm25
    \\62657c386b4b7f vcvtph2iubs 254(%rbx){1to16}, %ymm25
    \\62657c586b0b vcvtph2iubs (%rbx){1to32}, %zmm25
    \\62257c386bca vcvtph2iubs {rd-sae}, %zmm18, %zmm25
    \\62157f8a68ce vcvttbf162ibs %xmm30, %xmm9{%k2}{z}
    \\62657f18688b00010000 vcvttbf162ibs 256(%rbx){1to8}, %xmm25
    \\62157f2e684c8c03 vcvttbf162ibs 96(%r12,%r9,4), %ymm9{%k6}
    \\62657f38684b7f vcvttbf162ibs 254(%rbx){1to16}, %ymm25
    \\62157f4868ce vcvttbf162ibs %zmm30, %zmm9
    \\62657f58680b vcvttbf162ibs (%rbx){1to32}, %zmm25
    \\62657f08698c9400080000 vcvtbf162ibs 2048(%rsp,%rdx,4), %xmm25
    \\62657f18698b00010000 vcvtbf162ibs 256(%rbx){1to8}, %xmm25
    \\62f57f2869ca vcvtbf162ibs %ymm2, %ymm1
    \\62657f38694b7f vcvtbf162ibs 254(%rbx){1to16}, %ymm25
    \\62657f48694d80 vcvtbf162ibs -8192(%rbp), %zmm25
    \\62657f58690b vcvtbf162ibs (%rbx){1to32}, %zmm25
    \\62657f186a4b7f vcvttbf162iubs 254(%rbx){1to8}, %xmm25
    \\62657f186a8b00010000 vcvttbf162iubs 256(%rbx){1to8}, %xmm25
    \\62657f286a08 vcvttbf162iubs (%rax), %ymm25
    \\62657f386a4b7f vcvttbf162iubs 254(%rbx){1to16}, %ymm25
    \\62157fce6a4c8c03 vcvttbf162iubs 192(%r12,%r9,4), %zmm9{%k6}{z}
    \\62657f586a0b vcvttbf162iubs (%rbx){1to32}, %zmm25
    \\62257f0d6bca vcvtbf162iubs %xmm18, %xmm25{%k5}
    \\62657f186b8b00010000 vcvtbf162iubs 256(%rbx){1to8}, %xmm25
    \\62657f286b8c8a21000000 vcvtbf162iubs 33(%rdx,%rcx,4), %ymm25
    \\62657f386b4b7f vcvtbf162iubs 254(%rbx){1to16}, %ymm25
    \\62257f486bca vcvtbf162iubs %zmm18, %zmm25
    \\62657f586b0b vcvtbf162iubs (%rbx){1to32}, %zmm25
    \\62457c086d4c9d7f vcvttps2dqs 2032(%r13,%rbx,4), %xmm25
    \\62657c186d8b00020000 vcvttps2dqs 512(%rbx){1to4}, %xmm25
    \\62657c386d8b00020000 vcvttps2dqs 512(%rbx){1to8}, %ymm25
    \\62657c386d4b7f vcvttps2dqs 508(%rbx){1to8}, %ymm25
    \\62657c486d08 vcvttps2dqs (%rax), %zmm25
    \\62657c586d4b7f vcvttps2dqs 508(%rbx){1to16}, %zmm25
    \\6265fc186d0b vcvttpd2dqs (%rbx){1to2}, %xmm25
    \\6265fc186d8b00040000 vcvttpd2dqs 1024(%rbx){1to2}, %xmm25
    \\6215fcaa6dce vcvttpd2dqs %ymm30, %xmm9{%k2}{z}
    \\6265fc386d4b7f vcvttpd2dqs 1016(%rbx){1to4}, %xmm25
    \\6265fc486d8c9400200000 vcvttpd2dqs 8192(%rsp,%rdx,4), %ymm25
    \\6265fc586d0b vcvttpd2dqs (%rbx){1to8}, %ymm25
    \\62157d086dce vcvttps2qqs %xmm30, %xmm9
    \\62657d186d8b00020000 vcvttps2qqs 512(%rbx){1to2}, %xmm25
    \\62657d286d8c9400080000 vcvttps2qqs 2048(%rsp,%rdx,4), %ymm25
    \\62657d386d4b7f vcvttps2qqs 508(%rbx){1to4}, %ymm25
    \\62657d586d0b vcvttps2qqs (%rbx){1to8}, %zmm25
    \\62257d186dca vcvttps2qqs {sae}, %ymm18, %zmm25
    \\6265fd086d4d80 vcvttpd2qqs -2048(%rbp), %xmm25
    \\6265fd186d8b00040000 vcvttpd2qqs 1024(%rbx){1to2}, %xmm25
    \\6265fd386d4b7f vcvttpd2qqs 1016(%rbx){1to4}, %ymm25
    \\6225fd486dca vcvttpd2qqs %zmm18, %zmm25
    \\6265fd586d8b00040000 vcvttpd2qqs 1024(%rbx){1to8}, %zmm25
    \\62957e086dce vcvttss2sis %xmm30, %ecx
    \\62b57e186dca vcvttss2sis {sae}, %xmm18, %ecx
    \\62f57f086d8c8a09000000 vcvttsd2sis 9(%rdx,%rcx,4), %ecx
    \\62b57f186dca vcvttsd2sis {sae}, %xmm18, %ecx
    \\62f5fe086d4d80 vcvttss2sis -512(%rbp), %rcx
    \\62b5fe186dca vcvttss2sis {sae}, %xmm18, %rcx
    \\62b5ff186dca vcvttsd2sis {sae}, %xmm18, %rcx
    \\62457c086c4c9d7f vcvttps2udqs 2032(%r13,%rbx,4), %xmm25
    \\62657c186c4b7f vcvttps2udqs 508(%rbx){1to4}, %xmm25
    \\62657c386c8b00020000 vcvttps2udqs 512(%rbx){1to8}, %ymm25
    \\62657c386c0b vcvttps2udqs (%rbx){1to8}, %ymm25
    \\62657c586c8b00020000 vcvttps2udqs 512(%rbx){1to16}, %zmm25
    \\62657c586c4b7f vcvttps2udqs 508(%rbx){1to16}, %zmm25
    \\6265fc186c0b vcvttpd2udqs (%rbx){1to2}, %xmm25
    \\6265fc186c4b7f vcvttpd2udqs 1016(%rbx){1to2}, %xmm25
    \\6215fcaa6cce vcvttpd2udqs %ymm30, %xmm9{%k2}{z}
    \\6265fc386c0b vcvttpd2udqs (%rbx){1to4}, %xmm25
    \\6225fc4d6cca vcvttpd2udqs %zmm18, %ymm25{%k5}
    \\6265fc586c0b vcvttpd2udqs (%rbx){1to8}, %ymm25
    \\62157d086cce vcvttps2uqqs %xmm30, %xmm9
    \\62657d186c4b7f vcvttps2uqqs 508(%rbx){1to2}, %xmm25
    \\62657d286c8c9400080000 vcvttps2uqqs 2048(%rsp,%rdx,4), %ymm25
    \\62657d386c0b vcvttps2uqqs (%rbx){1to4}, %ymm25
    \\62057d486c4c8c03 vcvttps2uqqs 96(%r12,%r9,4), %zmm25
    \\62257d186cca vcvttps2uqqs {sae}, %ymm18, %zmm25
    \\6265fd086c4d80 vcvttpd2uqqs -2048(%rbp), %xmm25
    \\6265fd186c4b7f vcvttpd2uqqs 1016(%rbx){1to2}, %xmm25
    \\6265fd386c4b7f vcvttpd2uqqs 1016(%rbx){1to4}, %ymm25
    \\6265fd386c0b vcvttpd2uqqs (%rbx){1to4}, %ymm25
    \\6265fd486c8c8a41000000 vcvttpd2uqqs 65(%rdx,%rcx,4), %zmm25
    \\6265fd586c8b00040000 vcvttpd2uqqs 1024(%rbx){1to8}, %zmm25
    \\62f57e086c08 vcvttss2usis (%rax), %ecx
    \\62b57e186cca vcvttss2usis {sae}, %xmm18, %ecx
    \\62b57f086cca vcvttsd2usis %xmm18, %ecx
    \\62b57f186cca vcvttsd2usis {sae}, %xmm18, %ecx
    \\62f5fe086c8c9400020000 vcvttss2usis 512(%rsp,%rdx,4), %rcx
    \\62b5fe186cca vcvttss2usis {sae}, %xmm18, %rcx
    \\6295ff086c4c8c03 vcvttsd2usis 24(%r12,%r9,4), %rcx
    \\62b5ff186cca vcvttsd2usis {sae}, %xmm18, %rcx
    \\62657f086f08 vmovrsb (%rax), %xmm25
    \\62157fae6f4c8c03 vmovrsb 96(%r12,%r9,4), %ymm9{%k6}{z}
    \\62157f4e6f4c8c03 vmovrsb 192(%r12,%r9,4), %zmm9{%k6}
    \\6265ff086f8c8a11000000 vmovrsw 17(%rdx,%rcx,4), %xmm25
    \\6265ff286f8c9400100000 vmovrsw 4096(%rsp,%rdx,4), %ymm25
    \\6245ff486f4c9d7f vmovrsw 8128(%r13,%rbx,4), %zmm25
    \\62657e086f4d80 vmovrsd -2048(%rbp), %xmm25
    \\62057e286f4c8c03 vmovrsd 96(%r12,%r9,4), %ymm25
    \\62657e486f08 vmovrsd (%rax), %zmm25
    \\6215fe8e6f4c8c03 vmovrsq 48(%r12,%r9,4), %xmm9{%k6}{z}
    \\6215fe2e6f4c8c03 vmovrsq 96(%r12,%r9,4), %ymm9{%k6}
    \\6265fe486f8c8a41000000 vmovrsq 65(%rdx,%rcx,4), %zmm25
    \\62120c86524c8c03 vdpphps 48(%r12,%r9,4), %xmm30, %xmm9{%k6}{z}
    \\62626c10520b vdpphps (%rbx){1to4}, %xmm18, %xmm25
    \\62426c2552cc vdpphps %ymm12, %ymm18, %ymm25{%k5}
    \\62626c30528b00020000 vdpphps 512(%rbx){1to8}, %ymm18, %ymm25
    \\62626c40528c8a41000000 vdpphps 65(%rdx,%rcx,4), %zmm18, %zmm25
    \\62626c50524b7f vdpphps 508(%rbx){1to16}, %zmm18, %zmm25
    \\62f36e0842cb05 {evex} vmpsadbw $5, %xmm3, %xmm2, %xmm1
    \\62636e20424d8007 vmpsadbw $7, -4096(%rbp), %ymm18, %ymm25
    \\62436e4042cc05 vmpsadbw $5, %zmm12, %zmm18, %zmm25
    \\62026d00674c8c03 vcvt2ps2phx 48(%r12,%r9,4), %xmm18, %xmm25
    \\62626d10670b vcvt2ps2phx (%rbx){1to4}, %xmm18, %xmm25
    \\62626d30670b vcvt2ps2phx (%rbx){1to8}, %ymm18, %ymm25
    \\62626d30678b00020000 vcvt2ps2phx 512(%rbx){1to8}, %ymm18, %ymm25
    \\62426d40674c9d7f vcvt2ps2phx 8128(%r13,%rbx,4), %zmm18, %zmm25
    \\62626d50670b vcvt2ps2phx (%rbx){1to16}, %zmm18, %zmm25
    \\62120f06504c8c03 vpdpbssd 48(%r12,%r9,4), %xmm30, %xmm9{%k6}
    \\62626f10500b vpdpbssd (%rbx){1to4}, %xmm18, %xmm25
    \\62320f2050cf vpdpbssd %ymm23, %ymm30, %ymm9
    \\62626f30508b00020000 vpdpbssd 512(%rbx){1to8}, %ymm18, %ymm25
    \\62626f40508c9400200000 vpdpbssd 8192(%rsp,%rdx,4), %zmm18, %zmm25
    \\62626f50504b7f vpdpbssd 508(%rbx){1to16}, %zmm18, %zmm25
    \\62f26f0851cb {evex} vpdpbssds %xmm3, %xmm2, %xmm1
    \\62626f10510b vpdpbssds (%rbx){1to4}, %xmm18, %xmm25
    \\62626f20514d80 vpdpbssds -4096(%rbp), %ymm18, %ymm25
    \\62626f30518b00020000 vpdpbssds 512(%rbx){1to8}, %ymm18, %ymm25
    \\62626f50514b7f vpdpbssds 508(%rbx){1to16}, %zmm18, %zmm25
    \\62626e005008 vpdpbsud (%rax), %xmm18, %xmm25
    \\62626e10500b vpdpbsud (%rbx){1to4}, %xmm18, %xmm25
    \\62120ea6504c8c03 vpdpbsud 96(%r12,%r9,4), %ymm30, %ymm9{%k6}{z}
    \\62626e30508b00020000 vpdpbsud 512(%rbx){1to8}, %ymm18, %ymm25
    \\62426e4550cc vpdpbsud %zmm12, %zmm18, %zmm25{%k5}
    \\62626e50504b7f vpdpbsud 508(%rbx){1to16}, %zmm18, %zmm25
    \\62626e00518c8a11000000 vpdpbsuds 17(%rdx,%rcx,4), %xmm18, %xmm25
    \\62626e10510b vpdpbsuds (%rbx){1to4}, %xmm18, %xmm25
    \\62426e2051cc vpdpbsuds %ymm12, %ymm18, %ymm25
    \\62626e30518b00020000 vpdpbsuds 512(%rbx){1to8}, %ymm18, %ymm25
    \\62426e40514c9d7f vpdpbsuds 8128(%r13,%rbx,4), %zmm18, %zmm25
    \\62626e50514b7f vpdpbsuds 508(%rbx){1to16}, %zmm18, %zmm25
    \\62626c10508b00020000 vpdpbuud 512(%rbx){1to4}, %xmm18, %xmm25
    \\62626c10500b vpdpbuud (%rbx){1to4}, %xmm18, %xmm25
    \\62026c20504c8c03 vpdpbuud 96(%r12,%r9,4), %ymm18, %ymm25
    \\62626c30508b00020000 vpdpbuud 512(%rbx){1to8}, %ymm18, %ymm25
    \\62626c50500b vpdpbuud (%rbx){1to16}, %zmm18, %zmm25
    \\62626c50504b7f vpdpbuud 508(%rbx){1to16}, %zmm18, %zmm25
    \\62320c8251cf vpdpbuuds %xmm23, %xmm30, %xmm9{%k2}{z}
    \\62626c10510b vpdpbuuds (%rbx){1to4}, %xmm18, %xmm25
    \\62120c26514c8c03 vpdpbuuds 96(%r12,%r9,4), %ymm30, %ymm9{%k6}
    \\62626c30518b00020000 vpdpbuuds 512(%rbx){1to8}, %ymm18, %ymm25
    \\62320c4051cf vpdpbuuds %zmm23, %zmm30, %zmm9
    \\62626c50514b7f vpdpbuuds 508(%rbx){1to16}, %zmm18, %zmm25
    \\62626e00d28c9400080000 vpdpwsud 2048(%rsp,%rdx,4), %xmm18, %xmm25
    \\62626e10d20b vpdpwsud (%rbx){1to4}, %xmm18, %xmm25
    \\62f26e28d2cb {evex} vpdpwsud %ymm3, %ymm2, %ymm1
    \\62626e30d28b00020000 vpdpwsud 512(%rbx){1to8}, %ymm18, %ymm25
    \\62626e40d24d80 vpdpwsud -8192(%rbp), %zmm18, %zmm25
    \\62626e50d24b7f vpdpwsud 508(%rbx){1to16}, %zmm18, %zmm25
    \\62626e10d34b7f vpdpwsuds 508(%rbx){1to4}, %xmm18, %xmm25
    \\62626e10d30b vpdpwsuds (%rbx){1to4}, %xmm18, %xmm25
    \\62626e20d308 vpdpwsuds (%rax), %ymm18, %ymm25
    \\62626e30d38b00020000 vpdpwsuds 512(%rbx){1to8}, %ymm18, %ymm25
    \\62120ec6d34c8c03 vpdpwsuds 192(%r12,%r9,4), %zmm30, %zmm9{%k6}{z}
    \\62626e50d34b7f vpdpwsuds 508(%rbx){1to16}, %zmm18, %zmm25
    \\62426d05d2cc vpdpwusd %xmm12, %xmm18, %xmm25{%k5}
    \\62626d10d20b vpdpwusd (%rbx){1to4}, %xmm18, %xmm25
    \\62626d20d28c8a21000000 vpdpwusd 33(%rdx,%rcx,4), %ymm18, %ymm25
    \\62626d30d28b00020000 vpdpwusd 512(%rbx){1to8}, %ymm18, %ymm25
    \\62426d40d2cc vpdpwusd %zmm12, %zmm18, %zmm25
    \\62626d50d24b7f vpdpwusd 508(%rbx){1to16}, %zmm18, %zmm25
    \\62426d00d34c9d7f vpdpwusds 2032(%r13,%rbx,4), %xmm18, %xmm25
    \\62626d10d30b vpdpwusds (%rbx){1to4}, %xmm18, %xmm25
    \\62626d30d38b00020000 vpdpwusds 512(%rbx){1to8}, %ymm18, %ymm25
    \\62026d40d34c8c03 vpdpwusds 192(%r12,%r9,4), %zmm18, %zmm25
    \\62626d50d34b7f vpdpwusds 508(%rbx){1to16}, %zmm18, %zmm25
    \\62626c10d20b vpdpwuud (%rbx){1to4}, %xmm18, %xmm25
    \\62320ca2d2cf vpdpwuud %ymm23, %ymm30, %ymm9{%k2}{z}
    \\62626c30d28b00020000 vpdpwuud 512(%rbx){1to8}, %ymm18, %ymm25
    \\62120c46d24c8c03 vpdpwuud 192(%r12,%r9,4), %zmm30, %zmm9{%k6}
    \\62626c50d24b7f vpdpwuud 508(%rbx){1to16}, %zmm18, %zmm25
    \\62320c00d3cf vpdpwuuds %xmm23, %xmm30, %xmm9
    \\62626c10d30b vpdpwuuds (%rbx){1to4}, %xmm18, %xmm25
    \\62626c20d38c9400100000 vpdpwuuds 4096(%rsp,%rdx,4), %ymm18, %ymm25
    \\62626c30d38b00020000 vpdpwuuds 512(%rbx){1to8}, %ymm18, %ymm25
    \\62f26c48d3cb vpdpwuuds %zmm3, %zmm2, %zmm1
    \\62626c50d34b7f vpdpwuuds 508(%rbx){1to16}, %zmm18, %zmm25
    \\62626f00744d80 vcvt2ph2bf8 -2048(%rbp), %xmm18, %xmm25
    \\62626f10740b vcvt2ph2bf8 (%rbx){1to8}, %xmm18, %xmm25
    \\62626f30744b7f vcvt2ph2bf8 254(%rbx){1to16}, %ymm18, %ymm25
    \\62626f30748b00010000 vcvt2ph2bf8 256(%rbx){1to16}, %ymm18, %ymm25
    \\62626f407408 vcvt2ph2bf8 (%rax), %zmm18, %zmm25
    \\62626f50744b7f vcvt2ph2bf8 254(%rbx){1to32}, %zmm18, %zmm25
    \\62120c86744c8c03 vcvtbiasph2bf8 48(%r12,%r9,4), %xmm30, %xmm9{%k6}{z}
    \\62626c10740b vcvtbiasph2bf8 (%rbx){1to8}, %xmm18, %xmm25
    \\62426c2574cc vcvtbiasph2bf8 %ymm12, %ymm18, %xmm25{%k5}
    \\62626c30748b00010000 vcvtbiasph2bf8 256(%rbx){1to16}, %ymm18, %xmm25
    \\62626c40748c8a41000000 vcvtbiasph2bf8 65(%rdx,%rcx,4), %zmm18, %ymm25
    \\62626c50744b7f vcvtbiasph2bf8 254(%rbx){1to32}, %zmm18, %ymm25
    \\62227e0874ca vcvtph2bf8 %xmm18, %xmm25
    \\62627e18740b vcvtph2bf8 (%rbx){1to8}, %xmm25
    \\62427e28744c9d7f vcvtph2bf8y 4064(%r13,%rbx,4), %xmm25
    \\62627e38748b00010000 vcvtph2bf8 256(%rbx){1to16}, %xmm25
    \\62627e58748b00010000 vcvtph2bf8 256(%rbx){1to32}, %ymm25
    \\62627e58744b7f vcvtph2bf8 254(%rbx){1to32}, %ymm25
    \\62056f00744c8c03 vcvt2ph2bf8s 48(%r12,%r9,4), %xmm18, %xmm25
    \\62656f10740b vcvt2ph2bf8s (%rbx){1to8}, %xmm18, %xmm25
    \\62656f30740b vcvt2ph2bf8s (%rbx){1to16}, %ymm18, %ymm25
    \\62656f30748b00010000 vcvt2ph2bf8s 256(%rbx){1to16}, %ymm18, %ymm25
    \\62350fc274cf vcvt2ph2bf8s %zmm23, %zmm30, %zmm9{%k2}{z}
    \\62656f50744b7f vcvt2ph2bf8s 254(%rbx){1to32}, %zmm18, %zmm25
    \\62150c06744c8c03 vcvtbiasph2bf8s 48(%r12,%r9,4), %xmm30, %xmm9{%k6}
    \\62656c10740b vcvtbiasph2bf8s (%rbx){1to8}, %xmm18, %xmm25
    \\62350c2074cf vcvtbiasph2bf8s %ymm23, %ymm30, %xmm9
    \\62656c30748b00010000 vcvtbiasph2bf8s 256(%rbx){1to16}, %ymm18, %xmm25
    \\62656c40748c9400200000 vcvtbiasph2bf8s 8192(%rsp,%rdx,4), %zmm18, %ymm25
    \\62656c50744b7f vcvtbiasph2bf8s 254(%rbx){1to32}, %zmm18, %ymm25
    \\62f57e0874ca vcvtph2bf8s %xmm2, %xmm1
    \\62657e18740b vcvtph2bf8s (%rbx){1to8}, %xmm25
    \\62657e28744d80 vcvtph2bf8sy -4096(%rbp), %xmm25
    \\62657e38748b00010000 vcvtph2bf8s 256(%rbx){1to16}, %xmm25
    \\62657e58744b7f vcvtph2bf8s 254(%rbx){1to32}, %ymm25
    \\62656f001808 vcvt2ph2hf8 (%rax), %xmm18, %xmm25
    \\62656f10180b vcvt2ph2hf8 (%rbx){1to8}, %xmm18, %xmm25
    \\62150fa6184c8c03 vcvt2ph2hf8 96(%r12,%r9,4), %ymm30, %ymm9{%k6}{z}
    \\62656f30188b00010000 vcvt2ph2hf8 256(%rbx){1to16}, %ymm18, %ymm25
    \\62456f4518cc vcvt2ph2hf8 %zmm12, %zmm18, %zmm25{%k5}
    \\62656f50184b7f vcvt2ph2hf8 254(%rbx){1to32}, %zmm18, %zmm25
    \\62656c00188c8a11000000 vcvtbiasph2hf8 17(%rdx,%rcx,4), %xmm18, %xmm25
    \\62656c10180b vcvtbiasph2hf8 (%rbx){1to8}, %xmm18, %xmm25
    \\62456c2018cc vcvtbiasph2hf8 %ymm12, %ymm18, %xmm25
    \\62656c30188b00010000 vcvtbiasph2hf8 256(%rbx){1to16}, %ymm18, %xmm25
    \\62456c40184c9d7f vcvtbiasph2hf8 8128(%r13,%rbx,4), %zmm18, %ymm25
    \\62656c50184b7f vcvtbiasph2hf8 254(%rbx){1to32}, %zmm18, %ymm25
    \\62657e18188b00010000 vcvtph2hf8 256(%rbx){1to8}, %xmm25
    \\62657e18180b vcvtph2hf8 (%rbx){1to8}, %xmm25
    \\62057e28184c8c03 vcvtph2hf8y 96(%r12,%r9,4), %xmm25
    \\62657e38188b00010000 vcvtph2hf8 256(%rbx){1to16}, %xmm25
    \\62657e58180b vcvtph2hf8 (%rbx){1to32}, %ymm25
    \\62657e58184b7f vcvtph2hf8 254(%rbx){1to32}, %ymm25
    \\62350f821bcf vcvt2ph2hf8s %xmm23, %xmm30, %xmm9{%k2}{z}
    \\62656f101b0b vcvt2ph2hf8s (%rbx){1to8}, %xmm18, %xmm25
    \\62150f261b4c8c03 vcvt2ph2hf8s 96(%r12,%r9,4), %ymm30, %ymm9{%k6}
    \\62656f301b8b00010000 vcvt2ph2hf8s 256(%rbx){1to16}, %ymm18, %ymm25
    \\62350f401bcf vcvt2ph2hf8s %zmm23, %zmm30, %zmm9
    \\62656f501b4b7f vcvt2ph2hf8s 254(%rbx){1to32}, %zmm18, %zmm25
    \\62656c001b8c9400080000 vcvtbiasph2hf8s 2048(%rsp,%rdx,4), %xmm18, %xmm25
    \\62656c101b0b vcvtbiasph2hf8s (%rbx){1to8}, %xmm18, %xmm25
    \\62f56c281bcb vcvtbiasph2hf8s %ymm3, %ymm2, %xmm1
    \\62656c301b8b00010000 vcvtbiasph2hf8s 256(%rbx){1to16}, %ymm18, %xmm25
    \\62656c401b4d80 vcvtbiasph2hf8s -8192(%rbp), %zmm18, %ymm25
    \\62656c501b4b7f vcvtbiasph2hf8s 254(%rbx){1to32}, %zmm18, %ymm25
    \\62657e181b4b7f vcvtph2hf8s 254(%rbx){1to8}, %xmm25
    \\62657e181b0b vcvtph2hf8s (%rbx){1to8}, %xmm25
    \\62657e281b08 vcvtph2hf8sy (%rax), %xmm25
    \\62657e381b8b00010000 vcvtph2hf8s 256(%rbx){1to16}, %xmm25
    \\62157ece1b4c8c03 vcvtph2hf8s 192(%r12,%r9,4), %ymm9{%k6}{z}
    \\62657e581b4b7f vcvtph2hf8s 254(%rbx){1to32}, %ymm25
    \\62f57f081eca vcvthf82ph %xmm2, %xmm1
    \\62657f281e4d80 vcvthf82ph -2048(%rbp), %ymm25
    \\62257f481eca vcvthf82ph %ymm18, %zmm25
    \\62617d086e08 vmovd (%rax), %xmm25
    \\62257e086eca vmovw %xmm18, %xmm25
    \\8f6a78108c94e803000007000000 bextrl $7, 1000(%rsp,%rdx,4), %r9d
    \\8feaf810ca07000000 bextrq $7, %rdx, %rcx
    \\8f8930014c8b40 blcfill 64(%r11,%r9,4), %r9d
    \\8fc9c8014c8df8 blcfill -8(%r13,%rcx,4), %rsi
    \\8fe9300230 blci (%rax), %r9d
    \\8fe9c802b494e8030000 blci 1000(%rsp,%rdx,4), %rsi
    \\8fe93001ed blcic %ebp, %r9d
    \\8f89c8016c8b40 blcic 64(%r11,%r9,4), %rsi
    \\8fc970024c8df8 blcmsk -8(%r13,%rcx,4), %ecx
    \\8fe9c80208 blcmsk (%rax), %rsi
    \\8fe970019c94e8030000 blcs 1000(%rsp,%rdx,4), %ecx
    \\8fc9c801db blcs %r11, %rsi
    \\8f897001548b40 blsfill 64(%r11,%r9,4), %ecx
    \\8fc9b001548df8 blsfill -8(%r13,%rcx,4), %r9
    \\8fe9700130 blsic (%rax), %ecx
    \\8fe9b001b494e8030000 blsic 1000(%rsp,%rdx,4), %r9
    \\c4e271e3ac94e8030000 cmpaexadd %ecx, %ebp, 1000(%rsp,%rdx,4)
    \\c482e1e3548b40 cmpaexadd %rbx, %rdx, 64(%r11,%r9,4)
    \\c46231e718 cmpaxadd %r9d, %r11d, (%rax)
    \\c4c2e1e7548df8 cmpaxadd %rbx, %rdx, -8(%r13,%rcx,4)
    \\c46231e69c94e8030000 cmpbexadd %r9d, %r11d, 1000(%rsp,%rdx,4)
    \\c482f1e66c8b40 cmpbexadd %rcx, %rbp, 64(%r11,%r9,4)
    \\c4e261e210 cmpbxadd %ebx, %edx, (%rax)
    \\c4c2f1e26c8df8 cmpbxadd %rcx, %rbp, -8(%r13,%rcx,4)
    \\c4e261e49494e8030000 cmpexadd %ebx, %edx, 1000(%rsp,%rdx,4)
    \\c402b1e45c8b40 cmpexadd %r9, %r11, 64(%r11,%r9,4)
    \\c4e271ed28 cmpgexadd %ecx, %ebp, (%rax)
    \\c442b1ed5c8df8 cmpgexadd %r9, %r11, -8(%r13,%rcx,4)
    \\c4e271efac94e8030000 cmpgxadd %ecx, %ebp, 1000(%rsp,%rdx,4)
    \\c482e1ef548b40 cmpgxadd %rbx, %rdx, 64(%r11,%r9,4)
    \\c46231ee18 cmplexadd %r9d, %r11d, (%rax)
    \\c4c2e1ee548df8 cmplexadd %rbx, %rdx, -8(%r13,%rcx,4)
    \\c46231ec9c94e8030000 cmplxadd %r9d, %r11d, 1000(%rsp,%rdx,4)
    \\c482f1ec6c8b40 cmplxadd %rcx, %rbp, 64(%r11,%r9,4)
    \\c4e261e710 cmpnbexadd %ebx, %edx, (%rax)
    \\c4c2f1e76c8df8 cmpnbexadd %rcx, %rbp, -8(%r13,%rcx,4)
    \\c4e261e39494e8030000 cmpnbxadd %ebx, %edx, 1000(%rsp,%rdx,4)
    \\c402b1e35c8b40 cmpnbxadd %r9, %r11, 64(%r11,%r9,4)
    \\c4e271e528 cmpnexadd %ecx, %ebp, (%rax)
    \\c442b1e55c8df8 cmpnexadd %r9, %r11, -8(%r13,%rcx,4)
    \\c4e271efac94e8030000 cmpnlexadd %ecx, %ebp, 1000(%rsp,%rdx,4)
    \\c482e1ef548b40 cmpnlexadd %rbx, %rdx, 64(%r11,%r9,4)
    \\c46231ed18 cmpnlxadd %r9d, %r11d, (%rax)
    \\c4c2e1ed548df8 cmpnlxadd %rbx, %rdx, -8(%r13,%rcx,4)
    \\c46231e19c94e8030000 cmpnoxadd %r9d, %r11d, 1000(%rsp,%rdx,4)
    \\c482f1e16c8b40 cmpnoxadd %rcx, %rbp, 64(%r11,%r9,4)
    \\c4e261eb10 cmpnpxadd %ebx, %edx, (%rax)
    \\c4c2f1eb6c8df8 cmpnpxadd %rcx, %rbp, -8(%r13,%rcx,4)
    \\c4e261e99494e8030000 cmpnsxadd %ebx, %edx, 1000(%rsp,%rdx,4)
    \\c402b1e95c8b40 cmpnsxadd %r9, %r11, 64(%r11,%r9,4)
    \\c4e271e528 cmpnzxadd %ecx, %ebp, (%rax)
    \\c442b1e55c8df8 cmpnzxadd %r9, %r11, -8(%r13,%rcx,4)
    \\c4e271e0ac94e8030000 cmpoxadd %ecx, %ebp, 1000(%rsp,%rdx,4)
    \\c482e1e0548b40 cmpoxadd %rbx, %rdx, 64(%r11,%r9,4)
    \\c46231ea18 cmppxadd %r9d, %r11d, (%rax)
    \\c4c2e1ea548df8 cmppxadd %rbx, %rdx, -8(%r13,%rcx,4)
    \\c46231e89c94e8030000 cmpsxadd %r9d, %r11d, 1000(%rsp,%rdx,4)
    \\c482f1e86c8b40 cmpsxadd %rcx, %rbp, 64(%r11,%r9,4)
    \\c4e261e410 cmpzxadd %ebx, %edx, (%rax)
    \\c4c2f1e46c8df8 cmpzxadd %rcx, %rbp, -8(%r13,%rcx,4)
    \\660f78c60707 extrq $7, $7, %xmm6
    \\660f79ca extrq %xmm2, %xmm1
    \\66470f7d4c8b40 hsubpd 64(%r11,%r9,4), %xmm9
    \\f2410f7d748df8 hsubps -8(%r13,%rcx,4), %xmm6
    \\f20f78ca0707 insertq $7, $7, %xmm2, %xmm1
    \\f2440f79cd insertq %xmm5, %xmm9
    \\c5e54af1 kaddb %k1, %k3, %k6
    \\c4e1ed4acb kaddd %k3, %k2, %k1
    \\c4e1d44ac9 kaddq %k1, %k5, %k1
    \\c5e44af1 kaddw %k1, %k3, %k6
    \\c5ed41cb kandb %k3, %k2, %k1
    \\c4e1d541c9 kandd %k1, %k5, %k1
    \\c5e542f1 kandnb %k1, %k3, %k6
    \\c4e1ed42cb kandnd %k3, %k2, %k1
    \\c4e1d442c9 kandnq %k1, %k5, %k1
    \\c5e442f1 kandnw %k1, %k3, %k6
    \\c4e1ec41cb kandq %k3, %k2, %k1
    \\c5d441c9 kandw %k1, %k5, %k1
    \\c4c17990748df8 kmovb -8(%r13,%rcx,4), %k6
    \\c4c17991548df8 kmovb %k2, -8(%r13,%rcx,4)
    \\c5f992cd kmovb %ebp, %k1
    \\c5f993f3 kmovb %k3, %esi
    \\c481f990748b40 kmovd 64(%r11,%r9,4), %k6
    \\c4c1f9916c8df8 kmovd %k5, -8(%r13,%rcx,4)
    \\c4c17b92f3 kmovd %r11d, %k6
    \\c5fb93ca kmovd %k2, %ecx
    \\c4e1f890f3 kmovq %k3, %k6
    \\c4c1f8915c8df8 kmovq %k3, -8(%r13,%rcx,4)
    \\c4e1fb92ca kmovq %rdx, %k1
    \\c461fb93cd kmovq %k5, %r9
    \\c5f8908c94e8030000 kmovw 1000(%rsp,%rdx,4), %k1
    \\c4c17891548df8 kmovw %k2, -8(%r13,%rcx,4)
    \\c5f892cd kmovw %ebp, %k1
    \\c5f893f3 kmovw %k3, %esi
    \\c5f944ca knotb %k2, %k1
    \\c4e1f944cd knotd %k5, %k1
    \\c4e1f844f3 knotq %k3, %k6
    \\c5f844ca knotw %k2, %k1
    \\c5d545c9 korb %k1, %k5, %k1
    \\c4e1e545f1 kord %k1, %k3, %k6
    \\c4e1ec45cb korq %k3, %k2, %k1
    \\c5f998cd kortestb %k5, %k1
    \\c4e1f998f3 kortestd %k3, %k6
    \\c4e1f898ca kortestq %k2, %k1
    \\c5f898cd kortestw %k5, %k1
    \\c5e445f1 korw %k1, %k3, %k6
    \\c4e37932ca07 kshiftlb $7, %k2, %k1
    \\c4e37933cd07 kshiftld $7, %k5, %k1
    \\c4e3f933f307 kshiftlq $7, %k3, %k6
    \\c4e3f932ca07 kshiftlw $7, %k2, %k1
    \\c4e37930cd07 kshiftrb $7, %k5, %k1
    \\c4e37931f307 kshiftrd $7, %k3, %k6
    \\c4e3f931ca07 kshiftrq $7, %k2, %k1
    \\c4e3f930cd07 kshiftrw $7, %k5, %k1
    \\c5f999f3 ktestb %k3, %k6
    \\c4e1f999ca ktestd %k2, %k1
    \\c4e1f899cd ktestq %k5, %k1
    \\c5f899f3 ktestw %k3, %k6
    \\c5ed4bcb kunpckbw %k3, %k2, %k1
    \\c4e1d44bc9 kunpckdq %k1, %k5, %k1
    \\c5e44bf1 kunpckwd %k1, %k3, %k6
    \\c5ed46cb kxnorb %k3, %k2, %k1
    \\c4e1d546c9 kxnord %k1, %k5, %k1
    \\c4e1e446f1 kxnorq %k1, %k3, %k6
    \\c5ec46cb kxnorw %k3, %k2, %k1
    \\c5d547c9 kxorb %k1, %k5, %k1
    \\c4e1e547f1 kxord %k1, %k3, %k6
    \\c4e1ec47cb kxorq %k3, %k2, %k1
    \\c5d447c9 kxorw %k1, %k5, %k1
    \\c4827849448b40 ldtilecfg 64(%r11,%r9,4)
    \\8fe97812c1 llwpcb %ecx
    \\8fc9f812c1 llwpcb %r9
    \\8f8a7012448b4007000000 lwpins $7, 64(%r11,%r9,4), %ecx
    \\8fcab012448df807000000 lwpins $7, -8(%r13,%rcx,4), %r9
    \\8fea70120807000000 lwpval $7, (%rax), %ecx
    \\8feab0128c94e803000007000000 lwpval $7, 1000(%rsp,%rdx,4), %r9
    \\f20f2bac94e8030000 movntsd %xmm5, 1000(%rsp,%rdx,4)
    \\f3430f2b548b40 movntss %xmm2, 64(%r11,%r9,4)
    \\410f0f748df8bf pavgusb -8(%r13,%rcx,4), %mm6
    \\0f0f081d pf2id (%rax), %mm1
    \\0f0fb494e80300001c pf2iw 1000(%rsp,%rdx,4), %mm6
    \\0f0fcdae pfacc %mm5, %mm1
    \\430f0f748b409e pfadd 64(%r11,%r9,4), %mm6
    \\410f0f4c8df8b0 pfcmpeq -8(%r13,%rcx,4), %mm1
    \\0f0f3090 pfcmpge (%rax), %mm6
    \\0f0f8c94e8030000a0 pfcmpgt 1000(%rsp,%rdx,4), %mm1
    \\0f0ff3a4 pfmax %mm3, %mm6
    \\430f0f4c8b4094 pfmin 64(%r11,%r9,4), %mm1
    \\410f0f4c8df8b4 pfmul -8(%r13,%rcx,4), %mm1
    \\0f0f088a pfnacc (%rax), %mm1
    \\0f0f8c94e80300008e pfpnacc 1000(%rsp,%rdx,4), %mm1
    \\0f0fca96 pfrcp %mm2, %mm1
    \\430f0f4c8b40a6 pfrcpit1 64(%r11,%r9,4), %mm1
    \\410f0f748df8b6 pfrcpit2 -8(%r13,%rcx,4), %mm6
    \\0f0f08a7 pfrsqit1 (%rax), %mm1
    \\0f0fb494e803000097 pfrsqrt 1000(%rsp,%rdx,4), %mm6
    \\0f0fcd9a pfsub %mm5, %mm1
    \\430f0f748b40aa pfsubr 64(%r11,%r9,4), %mm6
    \\410f0f4c8df80d pi2fd -8(%r13,%rcx,4), %mm1
    \\0f0f300c pi2fw (%rax), %mm6
    \\0f0f8c94e8030000b7 pmulhrw 1000(%rsp,%rdx,4), %mm1
    \\0f0ff3bb pswapd %mm3, %mm6
    \\f30f01fd rmpquery 
    \\8fe97812c9 slwpcb %ecx
    \\8fc9f812c9 slwpcb %r9
    \\c4827949448b40 sttilecfg 64(%r11,%r9,4)
    \\8fe97001fa t1mskc %edx, %ecx
    \\8f89b0017c8b40 t1mskc 64(%r11,%r9,4), %r9
    \\c4e2716cf3 tcmmimfp16ps %tmm1, %tmm3, %tmm6
    \\c4e2606cca tcmmrlfp16ps %tmm3, %tmm2, %tmm1
    \\c4e2735ef3 tdpbssd %tmm1, %tmm3, %tmm6
    \\c4e2625eca tdpbsud %tmm3, %tmm2, %tmm1
    \\c4e2705ef3 tdpbuud %tmm1, %tmm3, %tmm6
    \\c4e2635cca tdpfp16ps %tmm3, %tmm2, %tmm1
    \\c4e27b4bb494e8030000 tileloadd 1000(%rsp,%rdx,4), %tmm6
    \\c4827b4a4c8b40 tileloaddrs 64(%r11,%r9,4), %tmm1
    \\c4e2794a0c20 tileloaddrst1 (%rax), %tmm1
    \\c4c2794b4c8df8 tileloaddt1 -8(%r13,%rcx,4), %tmm1
    \\c4e27849c0 tilerelease 
    \\c4827a4b5c8b40 tilestored %tmm3, 64(%r11,%r9,4)
    \\c4e27b49c8 tilezero %tmm1
    \\c4e27148f3 tmmultf32ps %tmm1, %tmm3, %tmm6
    \\8fe9300120 tzmsk (%rax), %r9d
    \\8fe9c801a494e8030000 tzmsk 1000(%rsp,%rdx,4), %rsi
    \\c4e27ab130 vbcstnebf162ps (%rax), %xmm6
    \\c4c27eb14c8df8 vbcstnebf162ps -8(%r13,%rcx,4), %ymm1
    \\c4e279b1b494e8030000 vbcstnesh2ps 1000(%rsp,%rdx,4), %xmm6
    \\c4027db14c8b40 vbcstnesh2ps 64(%r11,%r9,4), %ymm9
    \\c4e27ab008 vcvtneebf162ps (%rax), %xmm1
    \\c4427eb04c8df8 vcvtneebf162ps -8(%r13,%rcx,4), %ymm9
    \\c4e279b08c94e8030000 vcvtneeph2ps 1000(%rsp,%rdx,4), %xmm1
    \\c4827db0748b40 vcvtneeph2ps 64(%r11,%r9,4), %ymm6
    \\c4627bb008 vcvtneobf162ps (%rax), %xmm9
    \\c4c27fb0748df8 vcvtneobf162ps -8(%r13,%rcx,4), %ymm6
    \\c46278b08c94e8030000 vcvtneoph2ps 1000(%rsp,%rdx,4), %xmm9
    \\c4827cb04c8b40 vcvtneoph2ps 64(%r11,%r9,4), %ymm1
    \\c4c27a72748df8 {vex} vcvtneps2bf16x -8(%r13,%rcx,4), %xmm6
    \\c4627e7208 {vex} vcvtneps2bf16y (%rax), %xmm9
    \\c4e3a169b494e803000090 vfmaddpd 1000(%rsp,%rdx,4), %xmm9, %xmm11, %xmm6
    \\c443d569ca10 vfmaddpd %ymm10, %ymm1, %ymm5, %ymm9
    \\c4832169748b4020 vfmaddpd %xmm2, 64(%r11,%r9,4), %xmm11, %xmm6
    \\c4c36d694c8df840 vfmaddpd %ymm4, -8(%r13,%rcx,4), %ymm2, %ymm1
    \\c4e3a1683090 vfmaddps (%rax), %xmm9, %xmm11, %xmm6
    \\c4e3ed688c94e803000030 vfmaddps 1000(%rsp,%rdx,4), %ymm3, %ymm2, %ymm1
    \\c4e3a168f290 vfmaddps %xmm2, %xmm9, %xmm11, %xmm6
    \\c4836d684c8b4040 vfmaddps %ymm4, 64(%r11,%r9,4), %ymm2, %ymm1
    \\c443d16b4c8df810 vfmaddsd -8(%r13,%rcx,4), %xmm1, %xmm5, %xmm9
    \\c4e3696b0840 vfmaddsd %xmm4, (%rax), %xmm2, %xmm1
    \\c463d16a8c94e803000010 vfmaddss 1000(%rsp,%rdx,4), %xmm1, %xmm5, %xmm9
    \\c4e3e96acc30 vfmaddss %xmm4, %xmm3, %xmm2, %xmm1
    \\c403d15d4c8b4010 vfmaddsubpd 64(%r11,%r9,4), %xmm1, %xmm5, %xmm9
    \\c4c3a55d748df890 vfmaddsubpd -8(%r13,%rcx,4), %ymm9, %ymm11, %ymm6
    \\c463515d08a0 vfmaddsubpd %xmm10, (%rax), %xmm5, %xmm9
    \\c4e3255db494e803000020 vfmaddsubpd %ymm2, 1000(%rsp,%rdx,4), %ymm11, %ymm6
    \\c443d15cca10 vfmaddsubps %xmm10, %xmm1, %xmm5, %xmm9
    \\c483a55c748b4090 vfmaddsubps 64(%r11,%r9,4), %ymm9, %ymm11, %ymm6
    \\c4c3695c4c8df840 vfmaddsubps %xmm4, -8(%r13,%rcx,4), %xmm2, %xmm1
    \\c4e3255c3020 vfmaddsubps %ymm2, (%rax), %ymm11, %ymm6
    \\c4e3e95f8c94e803000030 vfmsubaddpd 1000(%rsp,%rdx,4), %xmm3, %xmm2, %xmm1
    \\c4e3a55ff290 vfmsubaddpd %ymm2, %ymm9, %ymm11, %ymm6
    \\c483695f4c8b4040 vfmsubaddpd %xmm4, 64(%r11,%r9,4), %xmm2, %xmm1
    \\c443555f4c8df8a0 vfmsubaddpd %ymm10, -8(%r13,%rcx,4), %ymm5, %ymm9
    \\c4e3e95e0830 vfmsubaddps (%rax), %xmm3, %xmm2, %xmm1
    \\c463d55e8c94e803000010 vfmsubaddps 1000(%rsp,%rdx,4), %ymm1, %ymm5, %ymm9
    \\c4e3e95ecc30 vfmsubaddps %xmm4, %xmm3, %xmm2, %xmm1
    \\c403555e4c8b40a0 vfmsubaddps %ymm10, 64(%r11,%r9,4), %ymm5, %ymm9
    \\c4c3a16d748df890 vfmsubpd -8(%r13,%rcx,4), %xmm9, %xmm11, %xmm6
    \\c463d56d0810 vfmsubpd (%rax), %ymm1, %ymm5, %ymm9
    \\c4e3216db494e803000020 vfmsubpd %xmm2, 1000(%rsp,%rdx,4), %xmm11, %xmm6
    \\c443d56dca10 vfmsubpd %ymm10, %ymm1, %ymm5, %ymm9
    \\c483a16c748b4090 vfmsubps 64(%r11,%r9,4), %xmm9, %xmm11, %xmm6
    \\c4c3ed6c4c8df830 vfmsubps -8(%r13,%rcx,4), %ymm3, %ymm2, %ymm1
    \\c4e3216c3020 vfmsubps %xmm2, (%rax), %xmm11, %xmm6
    \\c4e36d6c8c94e803000040 vfmsubps %ymm4, 1000(%rsp,%rdx,4), %ymm2, %ymm1
    \\c4e3a16ff290 vfmsubsd %xmm2, %xmm9, %xmm11, %xmm6
    \\c483696f4c8b4040 vfmsubsd %xmm4, 64(%r11,%r9,4), %xmm2, %xmm1
    \\c443d16e4c8df810 vfmsubss -8(%r13,%rcx,4), %xmm1, %xmm5, %xmm9
    \\c4e3696e0840 vfmsubss %xmm4, (%rax), %xmm2, %xmm1
    \\c463d1798c94e803000010 vfnmaddpd 1000(%rsp,%rdx,4), %xmm1, %xmm5, %xmm9
    \\c4e3ed79cc30 vfnmaddpd %ymm4, %ymm3, %ymm2, %ymm1
    \\c40351794c8b40a0 vfnmaddpd %xmm10, 64(%r11,%r9,4), %xmm5, %xmm9
    \\c4c32579748df820 vfnmaddpd %ymm2, -8(%r13,%rcx,4), %ymm11, %ymm6
    \\c463d1780810 vfnmaddps (%rax), %xmm1, %xmm5, %xmm9
    \\c4e3a578b494e803000090 vfnmaddps 1000(%rsp,%rdx,4), %ymm9, %ymm11, %ymm6
    \\c443d178ca10 vfnmaddps %xmm10, %xmm1, %xmm5, %xmm9
    \\c4832578748b4020 vfnmaddps %ymm2, 64(%r11,%r9,4), %ymm11, %ymm6
    \\c4c3e97b4c8df830 vfnmaddsd -8(%r13,%rcx,4), %xmm3, %xmm2, %xmm1
    \\c4e3217b3020 vfnmaddsd %xmm2, (%rax), %xmm11, %xmm6
    \\c4e3e97a8c94e803000030 vfnmaddss 1000(%rsp,%rdx,4), %xmm3, %xmm2, %xmm1
    \\c4e3a17af290 vfnmaddss %xmm2, %xmm9, %xmm11, %xmm6
    \\c483e97d4c8b4030 vfnmsubpd 64(%r11,%r9,4), %xmm3, %xmm2, %xmm1
    \\c443d57d4c8df810 vfnmsubpd -8(%r13,%rcx,4), %ymm1, %ymm5, %ymm9
    \\c4e3697d0840 vfnmsubpd %xmm4, (%rax), %xmm2, %xmm1
    \\c463557d8c94e8030000a0 vfnmsubpd %ymm10, 1000(%rsp,%rdx,4), %ymm5, %ymm9
    \\c4e3e97ccc30 vfnmsubps %xmm4, %xmm3, %xmm2, %xmm1
    \\c403d57c4c8b4010 vfnmsubps 64(%r11,%r9,4), %ymm1, %ymm5, %ymm9
    \\c4c3217c748df820 vfnmsubps %xmm2, -8(%r13,%rcx,4), %xmm11, %xmm6
    \\c463557c08a0 vfnmsubps %ymm10, (%rax), %ymm5, %ymm9
    \\c4e3a17fb494e803000090 vfnmsubsd 1000(%rsp,%rdx,4), %xmm9, %xmm11, %xmm6
    \\c443d17fca10 vfnmsubsd %xmm10, %xmm1, %xmm5, %xmm9
    \\c483a17e748b4090 vfnmsubss 64(%r11,%r9,4), %xmm9, %xmm11, %xmm6
    \\c4c3697e4c8df840 vfnmsubss %xmm4, -8(%r13,%rcx,4), %xmm2, %xmm1
    \\8fe9788130 vfrczpd (%rax), %xmm6
    \\8fe97c818c94e8030000 vfrczpd 1000(%rsp,%rdx,4), %ymm1
    \\8fc97880f3 vfrczps %xmm11, %xmm6
    \\8f897c804c8b40 vfrczps 64(%r11,%r9,4), %ymm1
    \\8f4978834c8df8 vfrczsd -8(%r13,%rcx,4), %xmm9
    \\8fe9788208 vfrczss (%rax), %xmm1
    \\c4a2b19234a0 vgatherdpd %xmm9, (%rax,%xmm12,4), %xmm6
    \\c4c2e5924c8df8 vgatherdpd %ymm3, -8(%r13,%xmm1,4), %ymm1
    \\c4e23192b494e8030000 vgatherdps %xmm9, 1000(%rsp,%xmm2,4), %xmm6
    \\c40275924c8b40 vgatherdps %ymm1, 64(%r11,%ymm9,4), %ymm9
    \\c4a2e1930ca0 vgatherqpd %xmm3, (%rax,%xmm12,4), %xmm1
    \\c442f5934c8df8 vgatherqpd %ymm1, -8(%r13,%ymm1,4), %ymm9
    \\c4e261938c94e8030000 vgatherqps %xmm3, 1000(%rsp,%xmm2,4), %xmm1
    \\c4823593748b40 vgatherqps %xmm9, 64(%r11,%ymm9,4), %xmm6
    \\c4c1697d4c8df8 vhsubpd -8(%r13,%rcx,4), %xmm2, %xmm1
    \\c5a57d30 vhsubpd (%rax), %ymm11, %ymm6
    \\c5eb7d8c94e8030000 vhsubps 1000(%rsp,%rdx,4), %xmm2, %xmm1
    \\c4c1277df1 vhsubps %ymm9, %ymm11, %ymm6
    \\8f8868a24c8b4040 vpcmov %xmm4, 64(%r11,%r9,4), %xmm2, %xmm1
    \\8f4854a24c8df8a0 vpcmov %ymm10, -8(%r13,%rcx,4), %ymm5, %ymm9
    \\8fe8e8a20830 vpcmov (%rax), %xmm3, %xmm2, %xmm1
    \\8f68d4a28c94e803000010 vpcmov 1000(%rsp,%rdx,4), %ymm1, %ymm5, %ymm9
    \\8fe868cccb07 vpcomb $7, %xmm3, %xmm2, %xmm1
    \\8f0850ce4c8b4007 vpcomd $7, 64(%r11,%r9,4), %xmm5, %xmm9
    \\8fc820cf748df807 vpcomq $7, -8(%r13,%rcx,4), %xmm11, %xmm6
    \\8f6850ec0807 vpcomub $7, (%rax), %xmm5, %xmm9
    \\8fe820eeb494e803000007 vpcomud $7, 1000(%rsp,%rdx,4), %xmm11, %xmm6
    \\8f6850efc907 vpcomuq $7, %xmm1, %xmm5, %xmm9
    \\8f8820ed748b4007 vpcomuw $7, 64(%r11,%r9,4), %xmm11, %xmm6
    \\8fc868cd4c8df807 vpcomw $7, -8(%r13,%rcx,4), %xmm2, %xmm1
    \\c4e2235030 vpdpbssd (%rax), %xmm11, %xmm6
    \\c4e26f508c94e8030000 vpdpbssd 1000(%rsp,%rdx,4), %ymm2, %ymm1
    \\c4c22351f1 vpdpbssds %xmm9, %xmm11, %xmm6
    \\c4826f514c8b40 vpdpbssds 64(%r11,%r9,4), %ymm2, %ymm1
    \\c44252504c8df8 vpdpbsud -8(%r13,%rcx,4), %xmm5, %xmm9
    \\c4e26e5008 vpdpbsud (%rax), %ymm2, %ymm1
    \\c46252518c94e8030000 vpdpbsuds 1000(%rsp,%rdx,4), %xmm5, %xmm9
    \\c4e26e51cb vpdpbsuds %ymm3, %ymm2, %ymm1
    \\c40250504c8b40 vpdpbuud 64(%r11,%r9,4), %xmm5, %xmm9
    \\c4c22450748df8 vpdpbuud -8(%r13,%rcx,4), %ymm11, %ymm6
    \\c462505108 vpdpbuuds (%rax), %xmm5, %xmm9
    \\c4e22451b494e8030000 vpdpbuuds 1000(%rsp,%rdx,4), %ymm11, %ymm6
    \\c46252d2c9 vpdpwsud %xmm1, %xmm5, %xmm9
    \\c48226d2748b40 vpdpwsud 64(%r11,%r9,4), %ymm11, %ymm6
    \\c4c26ad34c8df8 vpdpwsuds -8(%r13,%rcx,4), %xmm2, %xmm1
    \\c4e226d330 vpdpwsuds (%rax), %ymm11, %ymm6
    \\c4e269d28c94e8030000 vpdpwusd 1000(%rsp,%rdx,4), %xmm2, %xmm1
    \\c4c225d2f1 vpdpwusd %ymm9, %ymm11, %ymm6
    \\c48269d34c8b40 vpdpwusds 64(%r11,%r9,4), %xmm2, %xmm1
    \\c44255d34c8df8 vpdpwusds -8(%r13,%rcx,4), %ymm5, %ymm9
    \\c4e268d208 vpdpwuud (%rax), %xmm2, %xmm1
    \\c46254d28c94e8030000 vpdpwuud 1000(%rsp,%rdx,4), %ymm5, %ymm9
    \\c4e268d3cb vpdpwuuds %xmm3, %xmm2, %xmm1
    \\c40254d34c8b40 vpdpwuuds 64(%r11,%r9,4), %ymm5, %ymm9
    \\c4a2319034a0 vpgatherdd %xmm9, (%rax,%xmm12,4), %xmm6
    \\c4c265904c8df8 vpgatherdd %ymm3, -8(%r13,%ymm1,4), %ymm1
    \\c4e2b190b494e8030000 vpgatherdq %xmm9, 1000(%rsp,%xmm2,4), %xmm6
    \\c402f5904c8b40 vpgatherdq %ymm1, 64(%r11,%xmm9,4), %ymm9
    \\c4a261910ca0 vpgatherqd %xmm3, (%rax,%xmm12,4), %xmm1
    \\c44275914c8df8 vpgatherqd %xmm1, -8(%r13,%ymm1,4), %xmm9
    \\c4e2e1918c94e8030000 vpgatherqq %xmm3, 1000(%rsp,%xmm2,4), %xmm1
    \\c482b591748b40 vpgatherqq %ymm9, 64(%r11,%ymm9,4), %ymm6
    \\8fc978c2f3 vphaddbd %xmm11, %xmm6
    \\8f8978c34c8b40 vphaddbq 64(%r11,%r9,4), %xmm1
    \\8f4978c14c8df8 vphaddbw -8(%r13,%rcx,4), %xmm9
    \\8fe978cb08 vphadddq (%rax), %xmm1
    \\8f6978d28c94e8030000 vphaddubd 1000(%rsp,%rdx,4), %xmm9
    \\8fe978d3ca vphaddubq %xmm2, %xmm1
    \\8f0978d14c8b40 vphaddubw 64(%r11,%r9,4), %xmm9
    \\8fc978db748df8 vphaddudq -8(%r13,%rcx,4), %xmm6
    \\8f6978d608 vphadduwd (%rax), %xmm9
    \\8fe978d7b494e8030000 vphadduwq 1000(%rsp,%rdx,4), %xmm6
    \\8f6978c6cd vphaddwd %xmm5, %xmm9
    \\8f8978c7748b40 vphaddwq 64(%r11,%r9,4), %xmm6
    \\8fc978e14c8df8 vphsubbw -8(%r13,%rcx,4), %xmm1
    \\8fe978e330 vphsubdq (%rax), %xmm6
    \\8fe978e28c94e8030000 vphsubwd 1000(%rsp,%rdx,4), %xmm1
    \\8fc8209ef120 vpmacsdd %xmm2, %xmm9, %xmm11, %xmm6
    \\8f88689f4c8b4040 vpmacsdqh %xmm4, 64(%r11,%r9,4), %xmm2, %xmm1
    \\8f4850974c8df8a0 vpmacsdql %xmm10, -8(%r13,%rcx,4), %xmm5, %xmm9
    \\8fe8688e0840 vpmacssdd %xmm4, (%rax), %xmm2, %xmm1
    \\8f68508f8c94e8030000a0 vpmacssdqh %xmm10, 1000(%rsp,%rdx,4), %xmm5, %xmm9
    \\8fe86887cb40 vpmacssdql %xmm4, %xmm3, %xmm2, %xmm1
    \\8f0850864c8b40a0 vpmacsswd %xmm10, 64(%r11,%r9,4), %xmm5, %xmm9
    \\8fc82085748df820 vpmacssww %xmm2, -8(%r13,%rcx,4), %xmm11, %xmm6
    \\8f68509608a0 vpmacswd %xmm10, (%rax), %xmm5, %xmm9
    \\8fe82095b494e803000020 vpmacsww %xmm2, 1000(%rsp,%rdx,4), %xmm11, %xmm6
    \\8f6850a6c9a0 vpmadcsswd %xmm10, %xmm1, %xmm5, %xmm9
    \\8f8820b6748b4020 vpmadcswd %xmm2, 64(%r11,%r9,4), %xmm11, %xmm6
    \\c4c2e9b54c8df8 {vex} vpmadd52huq -8(%r13,%rcx,4), %xmm2, %xmm1
    \\c4e2a5b530 {vex} vpmadd52huq (%rax), %ymm11, %ymm6
    \\c4e2e9b48c94e8030000 {vex} vpmadd52luq 1000(%rsp,%rdx,4), %xmm2, %xmm1
    \\c4c2a5b4f1 {vex} vpmadd52luq %ymm9, %ymm11, %ymm6
    \\8f8868a34c8b4040 vpperm %xmm4, 64(%r11,%r9,4), %xmm2, %xmm1
    \\8f48d0a34c8df810 vpperm -8(%r13,%rcx,4), %xmm1, %xmm5, %xmm9
    \\8fe878c00807 vprotb $7, (%rax), %xmm1
    \\8f6970908c94e8030000 vprotb %xmm1, 1000(%rsp,%rdx,4), %xmm9
    \\8fe96090ca vprotb %xmm3, %xmm2, %xmm1
    \\8f0878c24c8b4007 vprotd $7, 64(%r11,%r9,4), %xmm9
    \\8fc93092748df8 vprotd %xmm9, -8(%r13,%rcx,4), %xmm6
    \\8f69d09208 vprotd (%rax), %xmm5, %xmm9
    \\8fe878c3b494e803000007 vprotq $7, 1000(%rsp,%rdx,4), %xmm6
    \\8f697093cd vprotq %xmm1, %xmm5, %xmm9
    \\8f89a093748b40 vprotq 64(%r11,%r9,4), %xmm11, %xmm6
    \\8fc878c14c8df807 vprotw $7, -8(%r13,%rcx,4), %xmm1
    \\8fe9309130 vprotw %xmm9, (%rax), %xmm6
    \\8fe9e8918c94e8030000 vprotw 1000(%rsp,%rdx,4), %xmm2, %xmm1
    \\8fc93098f3 vpshab %xmm9, %xmm11, %xmm6
    \\8f89e8984c8b40 vpshab 64(%r11,%r9,4), %xmm2, %xmm1
    \\8f49709a4c8df8 vpshad %xmm1, -8(%r13,%rcx,4), %xmm9
    \\8fe9e89a08 vpshad (%rax), %xmm2, %xmm1
    \\8f69709b8c94e8030000 vpshaq %xmm1, 1000(%rsp,%rdx,4), %xmm9
    \\8fe9609bca vpshaq %xmm3, %xmm2, %xmm1
    \\8f0970994c8b40 vpshaw %xmm1, 64(%r11,%r9,4), %xmm9
    \\8fc9a099748df8 vpshaw -8(%r13,%rcx,4), %xmm11, %xmm6
    \\8f69709408 vpshlb %xmm1, (%rax), %xmm9
    \\8fe9a094b494e8030000 vpshlb 1000(%rsp,%rdx,4), %xmm11, %xmm6
    \\8f697096cd vpshld %xmm1, %xmm5, %xmm9
    \\8f89a096748b40 vpshld 64(%r11,%r9,4), %xmm11, %xmm6
    \\8fc960974c8df8 vpshlq %xmm3, -8(%r13,%rcx,4), %xmm1
    \\8fe9a09730 vpshlq (%rax), %xmm11, %xmm6
    \\8fe960958c94e8030000 vpshlw %xmm3, 1000(%rsp,%rdx,4), %xmm1
    \\8fc93095f3 vpshlw %xmm9, %xmm11, %xmm6
    \\c4c27fccf3 vsha512msg1 %xmm11, %ymm6
    \\c4e27fcdca vsha512msg2 %ymm2, %ymm1
    \\c46257cbc9 vsha512rnds2 %xmm1, %ymm5, %ymm9
    \\c46250da8c94e8030000 vsm3msg1 1000(%rsp,%rdx,4), %xmm5, %xmm9
    \\c4e269dacb vsm3msg2 %xmm3, %xmm2, %xmm1
    \\c40351de4c8b4007 vsm3rnds2 $7, 64(%r11,%r9,4), %xmm5, %xmm9
    \\c4c222da748df8 vsm4key4 -8(%r13,%rcx,4), %xmm11, %xmm6
    \\c46256da08 vsm4key4 (%rax), %ymm5, %ymm9
    \\c4e223dab494e8030000 vsm4rnds4 1000(%rsp,%rdx,4), %xmm11, %xmm6
    \\c46257dac9 vsm4rnds4 %ymm1, %ymm5, %ymm9
    \\62416c0058cc vaddps %xmm12, %xmm18, %xmm25
    \\62310c0058cf vaddps %xmm23, %xmm30, %xmm9
    \\62416c0558cc vaddps %xmm12, %xmm18, %xmm25{%k5}
    \\62310c8258cf vaddps %xmm23, %xmm30, %xmm9{%k2}{z}
    \\62616c005808 vaddps (%rax), %xmm18, %xmm25
    \\62016c00584c8c03 vaddps 48(%r12,%r9,4), %xmm18, %xmm25
    \\62616c00584d80 vaddps -2048(%rbp), %xmm18, %xmm25
    \\62416c00584c9d7f vaddps 2032(%r13,%rbx,4), %xmm18, %xmm25
    \\62616c00588c9400080000 vaddps 2048(%rsp,%rdx,4), %xmm18, %xmm25
    \\62616c00588c8a11000000 vaddps 17(%rdx,%rcx,4), %xmm18, %xmm25
    \\62110c06584c8c03 vaddps 48(%r12,%r9,4), %xmm30, %xmm9{%k6}
    \\62110c86584c8c03 vaddps 48(%r12,%r9,4), %xmm30, %xmm9{%k6}{z}
    \\62616c10584b7f vaddps 508(%rbx){1to4}, %xmm18, %xmm25
    \\62616c10588b00020000 vaddps 512(%rbx){1to4}, %xmm18, %xmm25
    \\62f16c2858cb {evex} vaddps %ymm3, %ymm2, %ymm1
    \\62416c2058cc vaddps %ymm12, %ymm18, %ymm25
    \\62310c2058cf vaddps %ymm23, %ymm30, %ymm9
    \\62416c2558cc vaddps %ymm12, %ymm18, %ymm25{%k5}
    \\62310ca258cf vaddps %ymm23, %ymm30, %ymm9{%k2}{z}
    \\62616c205808 vaddps (%rax), %ymm18, %ymm25
    \\62016c20584c8c03 vaddps 96(%r12,%r9,4), %ymm18, %ymm25
    \\62416c20584c9d7f vaddps 4064(%r13,%rbx,4), %ymm18, %ymm25
    \\62616c20588c9400100000 vaddps 4096(%rsp,%rdx,4), %ymm18, %ymm25
    \\62616c20588c8a21000000 vaddps 33(%rdx,%rcx,4), %ymm18, %ymm25
    \\62110c26584c8c03 vaddps 96(%r12,%r9,4), %ymm30, %ymm9{%k6}
    \\62110ca6584c8c03 vaddps 96(%r12,%r9,4), %ymm30, %ymm9{%k6}{z}
    \\62616c30580b vaddps (%rbx){1to8}, %ymm18, %ymm25
    \\62616c30584b7f vaddps 508(%rbx){1to8}, %ymm18, %ymm25
    \\62f16c4858cb vaddps %zmm3, %zmm2, %zmm1
    \\62416c4058cc vaddps %zmm12, %zmm18, %zmm25
    \\62310c4058cf vaddps %zmm23, %zmm30, %zmm9
    \\62416c4558cc vaddps %zmm12, %zmm18, %zmm25{%k5}
    \\62310cc258cf vaddps %zmm23, %zmm30, %zmm9{%k2}{z}
    \\62416c1058cc vaddps {rn-sae}, %zmm12, %zmm18, %zmm25
    \\62416c3058cc vaddps {rd-sae}, %zmm12, %zmm18, %zmm25
    \\62416c5058cc vaddps {ru-sae}, %zmm12, %zmm18, %zmm25
    \\62616c405808 vaddps (%rax), %zmm18, %zmm25
    \\62016c40584c8c03 vaddps 192(%r12,%r9,4), %zmm18, %zmm25
    \\62616c40584d80 vaddps -8192(%rbp), %zmm18, %zmm25
    \\62416c40584c9d7f vaddps 8128(%r13,%rbx,4), %zmm18, %zmm25
    \\62616c40588c9400200000 vaddps 8192(%rsp,%rdx,4), %zmm18, %zmm25
    \\62110c46584c8c03 vaddps 192(%r12,%r9,4), %zmm30, %zmm9{%k6}
    \\62110cc6584c8c03 vaddps 192(%r12,%r9,4), %zmm30, %zmm9{%k6}{z}
    \\62616c50580b vaddps (%rbx){1to16}, %zmm18, %zmm25
    \\62616c50584b7f vaddps 508(%rbx){1to16}, %zmm18, %zmm25
    \\62616c50588b00020000 vaddps 512(%rbx){1to16}, %zmm18, %zmm25
    \\62f1fd085aca {evex} vcvtpd2ps %xmm2, %xmm1
    \\6221fd085aca vcvtpd2ps %xmm18, %xmm25
    \\6211fd085ace vcvtpd2ps %xmm30, %xmm9
    \\6221fd0d5aca vcvtpd2ps %xmm18, %xmm25{%k5}
    \\6211fd8a5ace vcvtpd2ps %xmm30, %xmm9{%k2}{z}
    \\6261fd085a08 vcvtpd2psx (%rax), %xmm25
    \\6201fd085a4c8c03 vcvtpd2psx 48(%r12,%r9,4), %xmm25
    \\6261fd085a4d80 vcvtpd2psx -2048(%rbp), %xmm25
    \\6241fd085a4c9d7f vcvtpd2psx 2032(%r13,%rbx,4), %xmm25
    \\6261fd085a8c8a11000000 vcvtpd2psx 17(%rdx,%rcx,4), %xmm25
    \\6211fd0e5a4c8c03 vcvtpd2psx 48(%r12,%r9,4), %xmm9{%k6}
    \\6211fd8e5a4c8c03 vcvtpd2psx 48(%r12,%r9,4), %xmm9{%k6}{z}
    \\6261fd185a4b7f vcvtpd2ps 1016(%rbx){1to2}, %xmm25
    \\6261fd185a8b00040000 vcvtpd2ps 1024(%rbx){1to2}, %xmm25
    \\6221fd285aca vcvtpd2ps %ymm18, %xmm25
    \\6211fd285ace vcvtpd2ps %ymm30, %xmm9
    \\6221fd2d5aca vcvtpd2ps %ymm18, %xmm25{%k5}
    \\6211fdaa5ace vcvtpd2ps %ymm30, %xmm9{%k2}{z}
    \\6261fd285a08 vcvtpd2psy (%rax), %xmm25
    \\6201fd285a4c8c03 vcvtpd2psy 96(%r12,%r9,4), %xmm25
    \\6261fd285a4d80 vcvtpd2psy -4096(%rbp), %xmm25
    \\6241fd285a4c9d7f vcvtpd2psy 4064(%r13,%rbx,4), %xmm25
    \\6261fd285a8c9400100000 vcvtpd2psy 4096(%rsp,%rdx,4), %xmm25
    \\6261fd285a8c8a21000000 vcvtpd2psy 33(%rdx,%rcx,4), %xmm25
    \\6211fd2e5a4c8c03 vcvtpd2psy 96(%r12,%r9,4), %xmm9{%k6}
    \\6211fdae5a4c8c03 vcvtpd2psy 96(%r12,%r9,4), %xmm9{%k6}{z}
    \\6261fd385a0b vcvtpd2ps (%rbx){1to4}, %xmm25
    \\6261fd385a4b7f vcvtpd2ps 1016(%rbx){1to4}, %xmm25
    \\62f1fd485aca vcvtpd2ps %zmm2, %ymm1
    \\6221fd485aca vcvtpd2ps %zmm18, %ymm25
    \\6211fd485ace vcvtpd2ps %zmm30, %ymm9
    \\6221fd4d5aca vcvtpd2ps %zmm18, %ymm25{%k5}
    \\6211fdca5ace vcvtpd2ps %zmm30, %ymm9{%k2}{z}
    \\6221fd185aca vcvtpd2ps {rn-sae}, %zmm18, %ymm25
    \\6221fd585aca vcvtpd2ps {ru-sae}, %zmm18, %ymm25
    \\6221fd785aca vcvtpd2ps {rz-sae}, %zmm18, %ymm25
    \\6261fd485a08 vcvtpd2ps (%rax), %ymm25
    \\6201fd485a4c8c03 vcvtpd2ps 192(%r12,%r9,4), %ymm25
    \\6241fd485a4c9d7f vcvtpd2ps 8128(%r13,%rbx,4), %ymm25
    \\6261fd485a8c9400200000 vcvtpd2ps 8192(%rsp,%rdx,4), %ymm25
    \\6261fd485a8c8a41000000 vcvtpd2ps 65(%rdx,%rcx,4), %ymm25
    \\6211fd4e5a4c8c03 vcvtpd2ps 192(%r12,%r9,4), %ymm9{%k6}
    \\6211fdce5a4c8c03 vcvtpd2ps 192(%r12,%r9,4), %ymm9{%k6}{z}
    \\6261fd585a0b vcvtpd2ps (%rbx){1to8}, %ymm25
    \\6261fd585a4b7f vcvtpd2ps 1016(%rbx){1to8}, %ymm25
    \\6261fd585a8b00040000 vcvtpd2ps 1024(%rbx){1to8}, %ymm25
    \\62f2ed087dcb vpermt2w %xmm3, %xmm2, %xmm1
    \\6242ed007dcc vpermt2w %xmm12, %xmm18, %xmm25
    \\62328d007dcf vpermt2w %xmm23, %xmm30, %xmm9
    \\6242ed057dcc vpermt2w %xmm12, %xmm18, %xmm25{%k5}
    \\6262ed007d08 vpermt2w (%rax), %xmm18, %xmm25
    \\6202ed007d4c8c03 vpermt2w 48(%r12,%r9,4), %xmm18, %xmm25
    \\6262ed007d4d80 vpermt2w -2048(%rbp), %xmm18, %xmm25
    \\6242ed007d4c9d7f vpermt2w 2032(%r13,%rbx,4), %xmm18, %xmm25
    \\6262ed007d8c9400080000 vpermt2w 2048(%rsp,%rdx,4), %xmm18, %xmm25
    \\6262ed007d8c8a11000000 vpermt2w 17(%rdx,%rcx,4), %xmm18, %xmm25
    \\62128d067d4c8c03 vpermt2w 48(%r12,%r9,4), %xmm30, %xmm9{%k6}
    \\62128d867d4c8c03 vpermt2w 48(%r12,%r9,4), %xmm30, %xmm9{%k6}{z}
    \\62f2ed287dcb vpermt2w %ymm3, %ymm2, %ymm1
    \\6242ed207dcc vpermt2w %ymm12, %ymm18, %ymm25
    \\62328d207dcf vpermt2w %ymm23, %ymm30, %ymm9
    \\6242ed257dcc vpermt2w %ymm12, %ymm18, %ymm25{%k5}
    \\62328da27dcf vpermt2w %ymm23, %ymm30, %ymm9{%k2}{z}
    \\6262ed207d08 vpermt2w (%rax), %ymm18, %ymm25
    \\6202ed207d4c8c03 vpermt2w 96(%r12,%r9,4), %ymm18, %ymm25
    \\6262ed207d4d80 vpermt2w -4096(%rbp), %ymm18, %ymm25
    \\6242ed207d4c9d7f vpermt2w 4064(%r13,%rbx,4), %ymm18, %ymm25
    \\6262ed207d8c9400100000 vpermt2w 4096(%rsp,%rdx,4), %ymm18, %ymm25
    \\6262ed207d8c8a21000000 vpermt2w 33(%rdx,%rcx,4), %ymm18, %ymm25
    \\62128da67d4c8c03 vpermt2w 96(%r12,%r9,4), %ymm30, %ymm9{%k6}{z}
    \\62f2ed487dcb vpermt2w %zmm3, %zmm2, %zmm1
    \\6242ed407dcc vpermt2w %zmm12, %zmm18, %zmm25
    \\62328d407dcf vpermt2w %zmm23, %zmm30, %zmm9
    \\6242ed457dcc vpermt2w %zmm12, %zmm18, %zmm25{%k5}
    \\62328dc27dcf vpermt2w %zmm23, %zmm30, %zmm9{%k2}{z}
    \\6202ed407d4c8c03 vpermt2w 192(%r12,%r9,4), %zmm18, %zmm25
    \\6262ed407d4d80 vpermt2w -8192(%rbp), %zmm18, %zmm25
    \\6242ed407d4c9d7f vpermt2w 8128(%r13,%rbx,4), %zmm18, %zmm25
    \\6262ed407d8c9400200000 vpermt2w 8192(%rsp,%rdx,4), %zmm18, %zmm25
    \\6262ed407d8c8a41000000 vpermt2w 65(%rdx,%rcx,4), %zmm18, %zmm25
    \\62128d467d4c8c03 vpermt2w 192(%r12,%r9,4), %zmm30, %zmm9{%k6}
    \\62128dc67d4c8c03 vpermt2w 192(%r12,%r9,4), %zmm30, %zmm9{%k6}{z}
    \\62616f002a08 vcvtsi2sdl (%rax), %xmm18, %xmm25
    \\62016f002a4c8c03 vcvtsi2sdl 12(%r12,%r9,4), %xmm18, %xmm25
    \\62616f002a4d80 vcvtsi2sdl -512(%rbp), %xmm18, %xmm25
    \\62616f002a8c9400020000 vcvtsi2sdl 512(%rsp,%rdx,4), %xmm18, %xmm25
    \\62616f002a8c8a05000000 vcvtsi2sdl 5(%rdx,%rcx,4), %xmm18, %xmm25
    \\62f17f082dca {evex} vcvtsd2si %xmm2, %ecx
    \\62917f082dce vcvtsd2si %xmm30, %ecx
    \\62b17f182dca vcvtsd2si {rn-sae}, %xmm18, %ecx
    \\62b17f382dca vcvtsd2si {rd-sae}, %xmm18, %ecx
    \\62b17f582dca vcvtsd2si {ru-sae}, %xmm18, %ecx
    \\62f17f082d08 {evex} vcvtsd2si (%rax), %ecx
    \\62917f082d4c8c03 {evex} vcvtsd2si 24(%r12,%r9,4), %ecx
    \\62f17f082d4d80 {evex} vcvtsd2si -1024(%rbp), %ecx
    \\62d17f082d4c9d7f {evex} vcvtsd2si 1016(%r13,%rbx,4), %ecx
    \\62f17f082d8c9400040000 {evex} vcvtsd2si 1024(%rsp,%rdx,4), %ecx
    \\62f17f082d8c8a09000000 {evex} vcvtsd2si 9(%rdx,%rcx,4), %ecx
    \\62f1ff082dca {evex} vcvtsd2si %xmm2, %rcx
    \\62b1ff082dca vcvtsd2si %xmm18, %rcx
    \\6291ff082dce vcvtsd2si %xmm30, %rcx
    \\62b1ff182dca vcvtsd2si {rn-sae}, %xmm18, %rcx
    \\62b1ff582dca vcvtsd2si {ru-sae}, %xmm18, %rcx
    \\62b1ff782dca vcvtsd2si {rz-sae}, %xmm18, %rcx
    \\62f1ff082d08 {evex} vcvtsd2si (%rax), %rcx
    \\6291ff082d4c8c03 {evex} vcvtsd2si 24(%r12,%r9,4), %rcx
    \\62f1ff082d4d80 {evex} vcvtsd2si -1024(%rbp), %rcx
    \\62d1ff082d4c9d7f {evex} vcvtsd2si 1016(%r13,%rbx,4), %rcx
    \\62f1ff082d8c9400040000 {evex} vcvtsd2si 1024(%rsp,%rdx,4), %rcx
    \\62f1ff082d8c8a09000000 {evex} vcvtsd2si 9(%rdx,%rcx,4), %rcx
    \\62027d03914c9403 vpgatherqd 12(%r12,%xmm26,4), %xmm25{%k3}
    \\62227d0b914cb580 vpgatherqd -512(%rbp,%xmm14,4), %xmm25{%k3}
    \\62427d0b914c9d7f vpgatherqd 508(%r13,%xmm3,4), %xmm25{%k3}
    \\62627d0b918c9400020000 vpgatherqd 512(%rsp,%xmm2,4), %xmm25{%k3}
    \\62627d0b918c8a05000000 vpgatherqd 5(%rdx,%xmm1,4), %xmm25{%k3}
    \\62127d06914c9403 vpgatherqd 12(%r12,%xmm26,4), %xmm9{%k6}
    \\62027d23914c9403 vpgatherqd 12(%r12,%ymm26,4), %xmm25{%k3}
    \\62227d2b914cb580 vpgatherqd -512(%rbp,%ymm14,4), %xmm25{%k3}
    \\62427d2b914c9d7f vpgatherqd 508(%r13,%ymm3,4), %xmm25{%k3}
    \\62627d2b918c9400020000 vpgatherqd 512(%rsp,%ymm2,4), %xmm25{%k3}
    \\62627d2b918c8a05000000 vpgatherqd 5(%rdx,%ymm1,4), %xmm25{%k3}
    \\62127d26914c9403 vpgatherqd 12(%r12,%ymm26,4), %xmm9{%k6}
    \\62027d43914c9403 vpgatherqd 12(%r12,%zmm26,4), %ymm25{%k3}
    \\62227d4b914cb580 vpgatherqd -512(%rbp,%zmm14,4), %ymm25{%k3}
    \\62427d4b914c9d7f vpgatherqd 508(%r13,%zmm3,4), %ymm25{%k3}
    \\62627d4b918c9400020000 vpgatherqd 512(%rsp,%zmm2,4), %ymm25{%k3}
    \\62627d4b918c8a05000000 vpgatherqd 5(%rdx,%zmm1,4), %ymm25{%k3}
    \\62127d46914c9403 vpgatherqd 12(%r12,%zmm26,4), %ymm9{%k6}
    \\62f27e0832d1 vpmovqb %xmm2, %xmm1
    \\62827e0832d1 vpmovqb %xmm18, %xmm25
    \\62427e0832f1 vpmovqb %xmm30, %xmm9
    \\62827e0d32d1 vpmovqb %xmm18, %xmm25{%k5}
    \\62427e8a32f1 vpmovqb %xmm30, %xmm9{%k2}{z}
    \\62e27e083210 vpmovqb %xmm18, (%rax)
    \\62827e0832548c03 vpmovqb %xmm18, 6(%r12,%r9,4)
    \\62e27e08325580 vpmovqb %xmm18, -256(%rbp)
    \\62c27e0832549d7f vpmovqb %xmm18, 254(%r13,%rbx,4)
    \\62e27e0832949400010000 vpmovqb %xmm18, 256(%rsp,%rdx,4)
    \\62027e0e32748c03 vpmovqb %xmm30, 6(%r12,%r9,4){%k6}
    \\62f27e2832d1 vpmovqb %ymm2, %xmm1
    \\62827e2832d1 vpmovqb %ymm18, %xmm25
    \\62427e2832f1 vpmovqb %ymm30, %xmm9
    \\62827e2d32d1 vpmovqb %ymm18, %xmm25{%k5}
    \\62427eaa32f1 vpmovqb %ymm30, %xmm9{%k2}{z}
    \\62827e2832548c03 vpmovqb %ymm18, 12(%r12,%r9,4)
    \\62e27e28325580 vpmovqb %ymm18, -512(%rbp)
    \\62c27e2832549d7f vpmovqb %ymm18, 508(%r13,%rbx,4)
    \\62e27e2832949400020000 vpmovqb %ymm18, 512(%rsp,%rdx,4)
    \\62e27e2832948a05000000 vpmovqb %ymm18, 5(%rdx,%rcx,4)
    \\62027e2e32748c03 vpmovqb %ymm30, 12(%r12,%r9,4){%k6}
    \\62827e4832d1 vpmovqb %zmm18, %xmm25
    \\62427e4832f1 vpmovqb %zmm30, %xmm9
    \\62827e4d32d1 vpmovqb %zmm18, %xmm25{%k5}
    \\62427eca32f1 vpmovqb %zmm30, %xmm9{%k2}{z}
    \\62e27e483210 vpmovqb %zmm18, (%rax)
    \\62827e4832548c03 vpmovqb %zmm18, 24(%r12,%r9,4)
    \\62e27e48325580 vpmovqb %zmm18, -1024(%rbp)
    \\62c27e4832549d7f vpmovqb %zmm18, 1016(%r13,%rbx,4)
    \\62e27e4832949400040000 vpmovqb %zmm18, 1024(%rsp,%rdx,4)
    \\62e27e4832948a09000000 vpmovqb %zmm18, 9(%rdx,%rcx,4)
    \\62027e4e32748c03 vpmovqb %zmm30, 24(%r12,%r9,4){%k6}
    \\62f1ed08d3cb {evex} vpsrlq %xmm3, %xmm2, %xmm1
    \\62318d00d3cf vpsrlq %xmm23, %xmm30, %xmm9
    \\6241ed05d3cc vpsrlq %xmm12, %xmm18, %xmm25{%k5}
    \\62318d82d3cf vpsrlq %xmm23, %xmm30, %xmm9{%k2}{z}
    \\6261ed00d308 vpsrlq (%rax), %xmm18, %xmm25
    \\6201ed00d34c8c03 vpsrlq 48(%r12,%r9,4), %xmm18, %xmm25
    \\6261ed00d34d80 vpsrlq -2048(%rbp), %xmm18, %xmm25
    \\6241ed00d34c9d7f vpsrlq 2032(%r13,%rbx,4), %xmm18, %xmm25
    \\6261ed00d38c9400080000 vpsrlq 2048(%rsp,%rdx,4), %xmm18, %xmm25
    \\6261ed00d38c8a11000000 vpsrlq 17(%rdx,%rcx,4), %xmm18, %xmm25
    \\62118d06d34c8c03 vpsrlq 48(%r12,%r9,4), %xmm30, %xmm9{%k6}
    \\62118d86d34c8c03 vpsrlq 48(%r12,%r9,4), %xmm30, %xmm9{%k6}{z}
    \\62f1ed28d3cb {evex} vpsrlq %xmm3, %ymm2, %ymm1
    \\6241ed20d3cc vpsrlq %xmm12, %ymm18, %ymm25
    \\62318d20d3cf vpsrlq %xmm23, %ymm30, %ymm9
    \\6241ed25d3cc vpsrlq %xmm12, %ymm18, %ymm25{%k5}
    \\62318da2d3cf vpsrlq %xmm23, %ymm30, %ymm9{%k2}{z}
    \\6261ed20d308 vpsrlq (%rax), %ymm18, %ymm25
    \\6201ed20d34c8c03 vpsrlq 48(%r12,%r9,4), %ymm18, %ymm25
    \\6261ed20d34d80 vpsrlq -2048(%rbp), %ymm18, %ymm25
    \\6261ed20d38c9400080000 vpsrlq 2048(%rsp,%rdx,4), %ymm18, %ymm25
    \\6261ed20d38c8a11000000 vpsrlq 17(%rdx,%rcx,4), %ymm18, %ymm25
    \\62118d26d34c8c03 vpsrlq 48(%r12,%r9,4), %ymm30, %ymm9{%k6}
    \\62118da6d34c8c03 vpsrlq 48(%r12,%r9,4), %ymm30, %ymm9{%k6}{z}
    \\62f1ed48d3cb vpsrlq %xmm3, %zmm2, %zmm1
    \\6241ed40d3cc vpsrlq %xmm12, %zmm18, %zmm25
    \\6241ed45d3cc vpsrlq %xmm12, %zmm18, %zmm25{%k5}
    \\62318dc2d3cf vpsrlq %xmm23, %zmm30, %zmm9{%k2}{z}
    \\6261ed40d308 vpsrlq (%rax), %zmm18, %zmm25
    \\6201ed40d34c8c03 vpsrlq 48(%r12,%r9,4), %zmm18, %zmm25
    \\6261ed40d34d80 vpsrlq -2048(%rbp), %zmm18, %zmm25
    \\6241ed40d34c9d7f vpsrlq 2032(%r13,%rbx,4), %zmm18, %zmm25
    \\6261ed40d38c9400080000 vpsrlq 2048(%rsp,%rdx,4), %zmm18, %zmm25
    \\6261ed40d38c8a11000000 vpsrlq 17(%rdx,%rcx,4), %zmm18, %zmm25
    \\62118d46d34c8c03 vpsrlq 48(%r12,%r9,4), %zmm30, %zmm9{%k6}
    \\62118dc6d34c8c03 vpsrlq 48(%r12,%r9,4), %zmm30, %zmm9{%k6}{z}
    \\62f1f50873d205 {evex} vpsrlq $5, %xmm2, %xmm1
    \\62b1b50073d205 vpsrlq $5, %xmm18, %xmm25
    \\6291b50873d605 vpsrlq $5, %xmm30, %xmm9
    \\6291b58a73d601 vpsrlq $1, %xmm30, %xmm9{%k2}{z}
    \\62f1b500731007 vpsrlq $7, (%rax), %xmm25
    \\6291b50073548c0307 vpsrlq $7, 48(%r12,%r9,4), %xmm25
    \\62f1b50073558007 vpsrlq $7, -2048(%rbp), %xmm25
    \\62d1b50073549d7f07 vpsrlq $7, 2032(%r13,%rbx,4), %xmm25
    \\62f1b5007394940008000007 vpsrlq $7, 2048(%rsp,%rdx,4), %xmm25
    \\62f1b50073948a1100000007 vpsrlq $7, 17(%rdx,%rcx,4), %xmm25
    \\6291b50e73548c0307 vpsrlq $7, 48(%r12,%r9,4), %xmm9{%k6}
    \\6291b58e73548c0307 vpsrlq $7, 48(%r12,%r9,4), %xmm9{%k6}{z}
    \\62f1b510731307 vpsrlq $7, (%rbx){1to2}, %xmm25
    \\62f1b51073537f07 vpsrlq $7, 1016(%rbx){1to2}, %xmm25
    \\62f1f52873d205 {evex} vpsrlq $5, %ymm2, %ymm1
    \\62b1b52073d205 vpsrlq $5, %ymm18, %ymm25
    \\6291b52873d605 vpsrlq $5, %ymm30, %ymm9
    \\62b1b52573d201 vpsrlq $1, %ymm18, %ymm25{%k5}
    \\6291b5aa73d601 vpsrlq $1, %ymm30, %ymm9{%k2}{z}
    \\62f1b520731007 vpsrlq $7, (%rax), %ymm25
    \\6291b52073548c0307 vpsrlq $7, 96(%r12,%r9,4), %ymm25
    \\62f1b52073558007 vpsrlq $7, -4096(%rbp), %ymm25
    \\62d1b52073549d7f07 vpsrlq $7, 4064(%r13,%rbx,4), %ymm25
    \\62f1b5207394940010000007 vpsrlq $7, 4096(%rsp,%rdx,4), %ymm25
    \\6291b52e73548c0307 vpsrlq $7, 96(%r12,%r9,4), %ymm9{%k6}
    \\6291b5ae73548c0307 vpsrlq $7, 96(%r12,%r9,4), %ymm9{%k6}{z}
    \\62f1b530731307 vpsrlq $7, (%rbx){1to4}, %ymm25
    \\62f1b53073930004000007 vpsrlq $7, 1024(%rbx){1to4}, %ymm25
    \\62f1f54873d205 vpsrlq $5, %zmm2, %zmm1
    \\6291b54873d605 vpsrlq $5, %zmm30, %zmm9
    \\62b1b54573d201 vpsrlq $1, %zmm18, %zmm25{%k5}
    \\6291b5ca73d601 vpsrlq $1, %zmm30, %zmm9{%k2}{z}
    \\62f1b540731007 vpsrlq $7, (%rax), %zmm25
    \\6291b54073548c0307 vpsrlq $7, 192(%r12,%r9,4), %zmm25
    \\62f1b54073558007 vpsrlq $7, -8192(%rbp), %zmm25
    \\62d1b54073549d7f07 vpsrlq $7, 8128(%r13,%rbx,4), %zmm25
    \\62f1b5407394940020000007 vpsrlq $7, 8192(%rsp,%rdx,4), %zmm25
    \\62f1b54073948a4100000007 vpsrlq $7, 65(%rdx,%rcx,4), %zmm25
    \\6291b54e73548c0307 vpsrlq $7, 192(%r12,%r9,4), %zmm9{%k6}
    \\6291b5ce73548c0307 vpsrlq $7, 192(%r12,%r9,4), %zmm9{%k6}{z}
    \\62f1b55073537f07 vpsrlq $7, 1016(%rbx){1to8}, %zmm25
    \\62f1b55073930004000007 vpsrlq $7, 1024(%rbx){1to8}, %zmm25
    \\62f17f086fca vmovdqu8 %xmm2, %xmm1
    \\62217f086fca vmovdqu8 %xmm18, %xmm25
    \\62117f086fce vmovdqu8 %xmm30, %xmm9
    \\62217f0d6fca vmovdqu8 %xmm18, %xmm25{%k5}
    \\62117f8a6fce vmovdqu8 %xmm30, %xmm9{%k2}{z}
    \\62017f086f4c8c03 vmovdqu8 48(%r12,%r9,4), %xmm25
    \\62617f086f4d80 vmovdqu8 -2048(%rbp), %xmm25
    \\62417f086f4c9d7f vmovdqu8 2032(%r13,%rbx,4), %xmm25
    \\62617f086f8c9400080000 vmovdqu8 2048(%rsp,%rdx,4), %xmm25
    \\62617f086f8c8a11000000 vmovdqu8 17(%rdx,%rcx,4), %xmm25
    \\62117f0e6f4c8c03 vmovdqu8 48(%r12,%r9,4), %xmm9{%k6}
    \\62117f8e6f4c8c03 vmovdqu8 48(%r12,%r9,4), %xmm9{%k6}{z}
    \\62f17f286fca vmovdqu8 %ymm2, %ymm1
    \\62217f286fca vmovdqu8 %ymm18, %ymm25
    \\62117f286fce vmovdqu8 %ymm30, %ymm9
    \\62217f2d6fca vmovdqu8 %ymm18, %ymm25{%k5}
    \\62117faa6fce vmovdqu8 %ymm30, %ymm9{%k2}{z}
    \\62617f286f08 vmovdqu8 (%rax), %ymm25
    \\62017f286f4c8c03 vmovdqu8 96(%r12,%r9,4), %ymm25
    \\62617f286f4d80 vmovdqu8 -4096(%rbp), %ymm25
    \\62417f286f4c9d7f vmovdqu8 4064(%r13,%rbx,4), %ymm25
    \\62617f286f8c9400100000 vmovdqu8 4096(%rsp,%rdx,4), %ymm25
    \\62617f286f8c8a21000000 vmovdqu8 33(%rdx,%rcx,4), %ymm25
    \\62117f2e6f4c8c03 vmovdqu8 96(%r12,%r9,4), %ymm9{%k6}
    \\62f17f486fca vmovdqu8 %zmm2, %zmm1
    \\62217f486fca vmovdqu8 %zmm18, %zmm25
    \\62117f486fce vmovdqu8 %zmm30, %zmm9
    \\62217f4d6fca vmovdqu8 %zmm18, %zmm25{%k5}
    \\62117fca6fce vmovdqu8 %zmm30, %zmm9{%k2}{z}
    \\62617f486f08 vmovdqu8 (%rax), %zmm25
    \\62617f486f4d80 vmovdqu8 -8192(%rbp), %zmm25
    \\62417f486f4c9d7f vmovdqu8 8128(%r13,%rbx,4), %zmm25
    \\62617f486f8c9400200000 vmovdqu8 8192(%rsp,%rdx,4), %zmm25
    \\62617f486f8c8a41000000 vmovdqu8 65(%rdx,%rcx,4), %zmm25
    \\62117f4e6f4c8c03 vmovdqu8 192(%r12,%r9,4), %zmm9{%k6}
    \\62117fce6f4c8c03 vmovdqu8 192(%r12,%r9,4), %zmm9{%k6}{z}
    \\62817f087f548c03 vmovdqu8 %xmm18, 48(%r12,%r9,4)
    \\62e17f087f5580 vmovdqu8 %xmm18, -2048(%rbp)
    \\62c17f087f549d7f vmovdqu8 %xmm18, 2032(%r13,%rbx,4)
    \\62e17f087f949400080000 vmovdqu8 %xmm18, 2048(%rsp,%rdx,4)
    \\62e17f087f948a11000000 vmovdqu8 %xmm18, 17(%rdx,%rcx,4)
    \\62017f0e7f748c03 vmovdqu8 %xmm30, 48(%r12,%r9,4){%k6}
    \\62817f287f548c03 vmovdqu8 %ymm18, 96(%r12,%r9,4)
    \\62e17f287f5580 vmovdqu8 %ymm18, -4096(%rbp)
    \\62c17f287f549d7f vmovdqu8 %ymm18, 4064(%r13,%rbx,4)
    \\62e17f287f949400100000 vmovdqu8 %ymm18, 4096(%rsp,%rdx,4)
    \\62e17f287f948a21000000 vmovdqu8 %ymm18, 33(%rdx,%rcx,4)
    \\62017f2e7f748c03 vmovdqu8 %ymm30, 96(%r12,%r9,4){%k6}
    \\62817f487f548c03 vmovdqu8 %zmm18, 192(%r12,%r9,4)
    \\62e17f487f5580 vmovdqu8 %zmm18, -8192(%rbp)
    \\62c17f487f549d7f vmovdqu8 %zmm18, 8128(%r13,%rbx,4)
    \\62e17f487f949400200000 vmovdqu8 %zmm18, 8192(%rsp,%rdx,4)
    \\62e17f487f948a41000000 vmovdqu8 %zmm18, 65(%rdx,%rcx,4)
    \\62017f4e7f748c03 vmovdqu8 %zmm30, 192(%r12,%r9,4){%k6}
    \\62f37c0866ca05 vfpclassph $5, %xmm2, %k1
    \\62b37c0866ca05 vfpclassph $5, %xmm18, %k1
    \\62937c0866ce05 vfpclassph $5, %xmm30, %k1
    \\62b37c0d66ca01 vfpclassph $1, %xmm18, %k1{%k5}
    \\62f37c08660807 vfpclassphx $7, (%rax), %k1
    \\62937c08664c8c0307 vfpclassphx $7, 48(%r12,%r9,4), %k1
    \\62f37c08664d8007 vfpclassphx $7, -2048(%rbp), %k1
    \\62f37c08668c940008000007 vfpclassphx $7, 2048(%rsp,%rdx,4), %k1
    \\62f37c08668c8a1100000007 vfpclassphx $7, 17(%rdx,%rcx,4), %k1
    \\62937c0e664c8c0307 vfpclassphx $7, 48(%r12,%r9,4), %k1{%k6}
    \\62f37c18660b07 vfpclassphx $7, (%rbx){1to8}, %k1
    \\62f37c18664b7f07 vfpclassphx $7, 254(%rbx){1to8}, %k1
    \\62b37c2866ca05 vfpclassph $5, %ymm18, %k1
    \\62937c2866ce05 vfpclassph $5, %ymm30, %k1
    \\62b37c2d66ca01 vfpclassph $1, %ymm18, %k1{%k5}
    \\62f37c28660807 vfpclassphy $7, (%rax), %k1
    \\62937c28664c8c0307 vfpclassphy $7, 96(%r12,%r9,4), %k1
    \\62f37c28664d8007 vfpclassphy $7, -4096(%rbp), %k1
    \\62d37c28664c9d7f07 vfpclassphy $7, 4064(%r13,%rbx,4), %k1
    \\62f37c28668c940010000007 vfpclassphy $7, 4096(%rsp,%rdx,4), %k1
    \\62f37c28668c8a2100000007 vfpclassphy $7, 33(%rdx,%rcx,4), %k1
    \\62937c2e664c8c0307 vfpclassphy $7, 96(%r12,%r9,4), %k1{%k6}
    \\62f37c38660b07 vfpclassphy $7, (%rbx){1to16}, %k1
    \\62f37c38668b0001000007 vfpclassphy $7, 256(%rbx){1to16}, %k1
    \\62f37c4866ca05 vfpclassph $5, %zmm2, %k1
    \\62b37c4866ca05 vfpclassph $5, %zmm18, %k1
    \\62937c4866ce05 vfpclassph $5, %zmm30, %k1
    \\62b37c4d66ca01 vfpclassph $1, %zmm18, %k1{%k5}
    \\62f37c48660807 vfpclassphz $7, (%rax), %k1
    \\62937c48664c8c0307 vfpclassphz $7, 192(%r12,%r9,4), %k1
    \\62f37c48664d8007 vfpclassphz $7, -8192(%rbp), %k1
    \\62f37c48668c940020000007 vfpclassphz $7, 8192(%rsp,%rdx,4), %k1
    \\62f37c48668c8a4100000007 vfpclassphz $7, 65(%rdx,%rcx,4), %k1
    \\62937c4e664c8c0307 vfpclassphz $7, 192(%r12,%r9,4), %k1{%k6}
    \\62f37c58664b7f07 vfpclassphz $7, 254(%rbx){1to32}, %k1
    \\62f37c58668b0001000007 vfpclassphz $7, 256(%rbx){1to32}, %k1
    \\62f16c4858d9 vaddps %zmm1, %zmm2, %zmm3
    \\c4e271921c90 vgatherdps %xmm1, (%rax,%xmm2,4), %xmm3
    \\c4e2f5931cd508000000 vgatherqpd %ymm1, 8(,%ymm2,8), %ymm3
    \\62f27d49921cd540000000 vgatherdps 64(,%zmm2,8), %zmm3{%k1}
    \\62f16c4cc2d90c vcmpneq_oqps %zmm1, %zmm2, %k3{%k4}
    \\62f36e08c2d901 vcmpltsh %xmm1, %xmm2, %k3
    \\62f36d481ed901 vpcmpltud %zmm1, %zmm2, %k3
    \\62f36d283fd904 vpcmpneqb %ymm1, %ymm2, %k3
    \\62f3ed581e1802 vpcmpleuq (%rax){1to8}, %zmm2, %k3
    \\8fe868ecd900 vpcomltub %xmm1, %xmm2, %xmm3
    \\62f36d4844d901 vpclmulhqlqdq %zmm1, %zmm2, %zmm3
    \\6562f17448585001 vaddps %gs:64(%rax), %zmm1, %zmm2
    \\6762f17448585001 vaddps 64(%eax), %zmm1, %zmm2
    \\c4e16858d9 {vex3} vaddps %xmm1, %xmm2, %xmm3
    \\c4e26d50d9 {vex} vpdpbusd %ymm1, %ymm2, %ymm3
    \\62f17f087808 vcvttsd2usil (%rax), %ecx
    \\62f1f6087b10 vcvtusi2ssq (%rax), %xmm1, %xmm2
    \\62e1f7502ad0 vcvtsi2sdq %rax, {ru-sae}, %xmm17, %xmm18
    \\c4e1fb92c8 kmovq %rax, %k1
    \\c5f898c9 kortestw %k1, %k1
;

pub const intel =
    \\62e174d3585010 vaddps zmm18{k3}{z}, zmm17, dword ptr [rax+64]{1to16}
    \\62f16c1858cb vaddps zmm1, zmm2, zmm3, {rn-sae}
    \\62f16c48584802 vaddps zmm1, zmm2, zmmword ptr [rax+128]
    \\62f16c18c2cb01 vcmpps k1, zmm2, zmm3, {sae}, 1
    \\62f27d49a01488 vpscatterdd dword ptr [rax+4*zmm1]{k1}, zmm2
    \\62f27d49921409 vgatherdps zmm2{k1}, dword ptr [rcx+zmm1]
    \\62f17e496f08 vmovdqu32 zmm1{k1}, [rax]
    \\c5fd5a08 vcvtpd2ps xmm1, ymmword ptr [rax]
    \\62f1fd385a08 vcvtpd2ps xmm1, qword ptr [rax]{1to4}
    \\c5f89008 kmovw k1, word ptr [rax]
    \\62f27d496308 vpcompressb zmmword ptr [rax]{k1}, zmm1
    \\c4e265930cd0 vgatherqps xmm1, dword ptr [rax+ymm2*8], xmm3
;
