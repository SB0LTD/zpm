//! Instructions of z/Architecture (s390x): the general and floating-point ones of a problem
//! program up to the z15, and the control instructions that are plain in form. The vectors and what
//! is rarer are in s390x_more.sig.
//!
//! `table` lists them by the shape of their operands, each as name:opcode, where the opcode is
//! the bytes or half bytes that say which it is, in the order in which they stand.

const std = @import("std");
const types = @import("types.sig");
const beyond = @import("s390x_more.sig");
const core = @import("core.sig");

const Asm = core.Asm;
const Lex = core.Lex;
const Error = types.Error;
const Fix = core.Fix;
const Fixup = core.Fixup;
const Mod = core.Mod;
const none = types.none;
const eql = std.mem.eql;

const F = enum {
    rr, // r1,r2
    rr_m, // m1,r2
    rr1, // r2, the first is in the opcode
    rre, // r1,r2
    rre1, // r1
    rrf_a, // r1,r2,r3 and perhaps m4
    rrf_b, // r1,r3,r2 and perhaps m4
    rrf_c, // r1,r2 and m3, which some can do without
    rrf_e, // r1,m3,r2 and perhaps m4
    rrd, // r1,r3,r2
    ri, // r1,i2
    ri_u,
    ri_b, // r1,label
    ri_c, // m1,label
    ril, // r1,i2
    ril_u,
    ril_b, // r1,label
    ril_c, // m1,label
    rie_a, // r1,i2,m3
    rie_a_u,
    rie_b, // r1,r2,m3,label
    rie_c, // r1,i2,m3,label
    rie_c_u,
    rie_d, // r1,r3,i2
    rie_e, // r1,r3,label
    rie_f, // r1,r2,i3,i4 and perhaps i5
    rie_g, // r1,i2,m3
    rsi, // r1,r3,label
    rx, // r1,d(x,b)
    rx_m, // m1,d(x,b)
    rxy,
    rxy_m,
    rxe, // floats
    rxf, // r1,r3,d(x,b)
    rs, // r1,r3,d(b)
    rs1, // r1,d(b)
    rsy,
    rsy_m, // r1,d(b),m3
    si, // d(b),i2
    siy,
    siy1, // d(b)
    sil,
    sil_u,
    s, // d(b)
    ss, // d(l,b),d(b)
    ss_a, // d(l1,b),d(l2,b)
    sse, // d(b),d(b)
    i, // i
    fixed,
};
const table = [_]struct { F, []const u8 }{
    .{ .rr, "lr:18 ltr:12 lcr:13 lpr:10 lnr:11 ar:1a sr:1b alr:1e slr:1f mr:1c dr:1d nr:14 clr:15 or:16 xr:17 cr:19 bctr:06 bsm:0b bassm:0c basr:0d balr:05 mvcl:0e clcl:0f " ++
        "ldr:28 ler:38 ltdr:22 lter:32 lcdr:23 lcer:33 lpdr:20 lper:30 lndr:21 lner:31 adr:2a aer:3a sdr:2b ser:3b mdr:2c ddr:2d der:3d cdr:29 cer:39" },
    .{ .rr_m, "bcr:07" },
    .{ .rr1, "br:07f bor:071 bhr:072 bpr:072 bnler:073 blr:074 bmr:074 bnher:075 blhr:076 bner:077 bnzr:077 ber:078 bzr:078 bnlhr:079 bher:07a bnlr:07b bnmr:07b bler:07c bnhr:07d bnpr:07d bnor:07e nopr:070" },
    .{ .rre, "lgr:b904 ltgr:b902 lcgr:b903 lpgr:b900 lngr:b901 lgfr:b914 ltgfr:b912 lcgfr:b913 lpgfr:b910 lngfr:b911 llgfr:b916 llgtr:b917 " ++
        "lbr:b926 lhr:b927 lgbr:b906 lghr:b907 llcr:b994 llhr:b995 llgcr:b984 llghr:b985 lrvr:b91f lrvgr:b90f " ++
        "agr:b908 agfr:b918 sgr:b909 sgfr:b919 algr:b90a algfr:b91a slgr:b90b slgfr:b91b alcr:b998 alcgr:b988 slbr:b999 slbgr:b989 " ++
        "msr:b252 msgr:b90c msgfr:b91c mlr:b996 mlgr:b986 dlr:b997 dlgr:b987 dsgr:b90d dsgfr:b91d " ++
        "ngr:b980 ogr:b981 xgr:b982 cgr:b920 cgfr:b930 clgr:b921 clgfr:b931 flogr:b983 bctgr:b946 " ++
        "ear:b24f sar:b24e cpya:b24d epsw:b98d epair:b99a esair:b99b srst:b25e srstu:b9be mvst:b255 clst:b25d cksm:b241 cuse:b257 " ++
        "km:b92e kmc:b92f kimd:b93e klmd:b93f kmac:b91e kmf:b92a kmo:b92b pcc:b92c0 " ++
        "ldgr:b3c1 lgdr:b3cd ldxr:25 lxr:b365 lcdfr:b373 lpdfr:b370 lndfr:b371 " ++
        "ltdbr:b312 ltebr:b302 ltxbr:b342 lcdbr:b313 lcebr:b303 lcxbr:b343 lpdbr:b310 lpebr:b300 lpxbr:b340 lndbr:b311 lnebr:b301 lnxbr:b341 " ++
        "adbr:b31a aebr:b30a axbr:b34a sdbr:b31b sebr:b30b sxbr:b34b mdbr:b31c meebr:b317 mxbr:b34c mdebr:b30c mxdbr:b307 ddbr:b31d debr:b30d dxbr:b34d " ++
        "cdbr:b319 cebr:b309 cxbr:b349 kdbr:b318 kebr:b308 kxbr:b348 sqdbr:b315 sqebr:b314 sqxbr:b316 " ++
        "ldebr:b304 ledbr:b344 lxdbr:b305 lxebr:b306 ldxbr:b345 lexbr:b346 cefbr:b394 cdfbr:b395 cxfbr:b396 cegbr:b3a4 cdgbr:b3a5 cxgbr:b3a6 " ++
        "iske:b229 rrbe:b22a stura:b246 lura:b24b lurag:b905 servc:b220" },
    .{ .rre1, "ipm:b222 lzdr:b375 lzer:b374 lzxr:b376 efpc:b38c sfpc:b384 epar:b226 esar:b227 ssar:b225 iac:b224" },
    .{ .rrf_a, "ark:b9f8 agrk:b9e8 srk:b9f9 sgrk:b9e9 alrk:b9fa algrk:b9ea slrk:b9fb slgrk:b9eb nrk:b9f4 ngrk:b9e4 ork:b9f6 ogrk:b9e6 xrk:b9f7 xgrk:b9e7 " ++
        "msrkc:b9fd msgrkc:b9ed mgrk:b9ec nnrk:b974 nngrk:b964 nork:b976 nogrk:b966 nxrk:b977 nxgrk:b967 ncrk:b9f5 ncgrk:b9e5 ocrk:b975 ocgrk:b965 selr:b9f0 selgr:b9e3 selfhr:b9c0 " ++
        "ahhhr:b9c8 ahhlr:b9d8 alhhhr:b9ca alhhlr:b9da shhhr:b9c9 shhlr:b9d9 slhhhr:b9cb slhhlr:b9db" },
    .{ .rrf_b, "cpsdr:b372 didbr:b35b diebr:b353 kma:b929 kmctr:b92d" },
    .{ .rrf_c, "popcnt:b9e1 locr:b9f2 locgr:b9e2 locfhr:b9e0 crt:b972 cgrt:b960 clrt:b973 clgrt:b961 cu14:b9b0 cu24:b9b1 cu41:b9b2 cu42:b9b3 cu12:b2a7 cu21:b2a6 cutfu:b2a7 cuutf:b2a6 troo:b993 trot:b992 trto:b991 trtt:b990" },
    .{ .rrf_e, "fidbr:b35f fiebr:b357 fixbr:b347 cfdbr:b399 cfebr:b398 cfxbr:b39a cgdbr:b3a9 cgebr:b3a8 cgxbr:b3aa clfdbr:b39d clfebr:b39c clfxbr:b39e clgdbr:b3ad clgebr:b3ac clgxbr:b3ae " ++
        "cdlfbr:b391 celfbr:b390 cxlfbr:b392 cdlgbr:b3a1 celgbr:b3a0 cxlgbr:b3a2 cdfbra:b395 cefbra:b394 cxfbra:b396 cdgbra:b3a5 cegbra:b3a4 cxgbra:b3a6 fidbra:b35f fiebra:b357 fixbra:b347 " ++
        "cfdbra:b399 cfebra:b398 cfxbra:b39a cgdbra:b3a9 cgebra:b3a8 cgxbra:b3aa ledbra:b344 ldxbra:b345 lexbra:b346" },
    .{ .rrd, "madbr:b31e maebr:b30e msdbr:b31f msebr:b30f" },
    .{ .ri, "lhi:a78 lghi:a79 ahi:a7a aghi:a7b mhi:a7c mghi:a7d chi:a7e cghi:a7f" },
    .{ .ri_u, "iihh:a50 iihl:a51 iilh:a52 iill:a53 nihh:a54 nihl:a55 nilh:a56 nill:a57 llghi:a5f oihh:a58 oihl:a59 oilh:a5a oill:a5b llihh:a5c llihl:a5d llilh:a5e llill:a5f " ++
        "tmlh:a70 tmll:a71 tmhh:a72 tmhl:a73 tmh:a70 tml:a71" },
    .{ .ri_b, "bras:a75 brct:a76 brctg:a77 jas:a75 jct:a76 jctg:a77" },
    .{ .ri_c, "brc:a74" },
    .{ .ril, "lgfi:c01 msgfi:c20 msfi:c21 agfi:c28 afi:c29 cgfi:c2c cfi:c2d aih:cc8 alsih:cca alsihn:ccb cih:ccd" },
    .{ .ril_u, "xihf:c06 xilf:c07 iihf:c08 iilf:c09 nihf:c0a nilf:c0b oihf:c0c oilf:c0d llihf:c0e llilf:c0f slgfi:c24 slfi:c25 algfi:c2a alfi:c2b clgfi:c2e lfi:c09 llgfi:c0f clfi:c2f clih:ccf" },
    .{ .ril_b, "larl:c00 brasl:c05 jasl:c05 lgrl:c48 lgfrl:c4c llgfrl:c4e lrl:c4d lhrl:c45 lghrl:c44 llhrl:c42 llghrl:c46 stgrl:c4b strl:c4f sthrl:c47 exrl:c60 " ++
        "cgrl:c68 cgfrl:c6c crl:c6d chrl:c65 cghrl:c64 clgrl:c6a clgfrl:c6e clrl:c6f clhrl:c67 clghrl:c66 brcth:cc6" },
    .{ .ril_c, "brcl:c04 pfdrl:c62" },
    .{ .rie_a, "cit:ec72 cgit:ec70" },
    .{ .rie_a_u, "clfit:ec73 clgit:ec71" },
    .{ .rie_b, "crj:ec76 cgrj:ec64 clrj:ec77 clgrj:ec65" },
    .{ .rie_c, "cij:ec7e cgij:ec7c" },
    .{ .rie_c_u, "clij:ec7f clgij:ec7d" },
    .{ .rie_d, "ahik:ecd8 aghik:ecd9 alhsik:ecda alghsik:ecdb" },
    .{ .rie_e, "brxhg:ec44 brxlg:ec45 jxhg:ec44 jxleg:ec45" },
    .{ .rie_f, "rnsbg:ec54 risbg:ec55 rosbg:ec56 rxsbg:ec57 risbgn:ec59 risblg:ec51 risbhg:ec5d" },
    .{ .rie_g, "lochi:ec42 locghi:ec46 lochhi:ec4e" },
    .{ .rsi, "brxh:84 brxle:85 jxh:84 jxle:85" },
    .{ .rx, "la:41 stc:42 ic:43 ex:44 bal:45 bct:46 sth:40 lh:48 ch:49 ah:4a sh:4b mh:4c bas:4d cvd:4e cvb:4f st:50 lae:51 n:54 cl:55 o:56 x:57 l:58 c:59 a:5a s:5b m:5c d:5d al:5e sl:5f " ++
        "std:60 ld:68 ste:70 le:78 ad:6a sd:6b md:6c dd:6d cd:69" },
    .{ .rx_m, "bc:47" },
    .{ .rxy, "lg:e304 ltg:e302 lt:e312 lgf:e314 ltgf:e332 llgf:e316 llgt:e317 lgh:e315 lgb:e377 lb:e376 llgc:e390 llgh:e391 llc:e394 llh:e395 ly:e358 lhy:e378 icy:e373 lrvg:e30f lrv:e31e lrvh:e31f lpq:e38f lat:e39f lgat:e385 " ++
        "stg:e324 sty:e350 sthy:e370 stcy:e372 strvg:e32f strv:e33e strvh:e33f stpq:e38e lay:e371 laey:e375 cvdg:e32e cvbg:e30e cvdy:e326 cvby:e306 " ++
        "ag:e308 agf:e318 agh:e338 sg:e309 sgf:e319 sgh:e339 alg:e30a algf:e31a slg:e30b slgf:e31b alc:e398 alcg:e388 slb:e399 slbg:e389 ay:e35a sy:e35b ahy:e37a shy:e37b aly:e35e sly:e35f " ++
        "msy:e351 msg:e30c msgf:e31c mhy:e37c mgh:e33c mg:e384 msc:e353 msgc:e383 mfy:e35c ml:e396 mlg:e386 dl:e397 dlg:e387 dsg:e30d dsgf:e31d " ++
        "ng:e380 og:e381 xg:e382 ny:e354 oy:e356 xy:e357 cg:e320 cgf:e330 cgh:e334 clg:e321 clgf:e331 cy:e359 cly:e355 chy:e379 bctg:e346 ntstg:e325 " ++
        "ldy:ed65 ley:ed64 stdy:ed67 stey:ed66 lfh:e3ca stfh:e3cb lbh:e3c0 lhh:e3c4 llch:e3c2 llhh:e3c6 stch:e3c3 sthh:e3c7 lzrf:e33b lzrg:e32a llzrgf:e33a" },
    .{ .rxy_m, "pfd:e336" },
    .{ .rxe, "ldeb:ed04 lxdb:ed05 lxeb:ed06 adb:ed1a aeb:ed0a sdb:ed1b seb:ed0b mdb:ed1c meeb:ed17 mdeb:ed0c mxdb:ed07 ddb:ed1d deb:ed0d cdb:ed19 ceb:ed09 kdb:ed18 keb:ed08 sqdb:ed15 sqeb:ed14 tcdb:ed11 tceb:ed10 tcxb:ed12" },
    .{ .rxf, "madb:ed1e maeb:ed0e msdb:ed1f mseb:ed0f" },
    .{ .rs, "stm:90 lm:98 lam:9a stam:9b cs:ba cds:bb icm:bf stcm:be clm:bd bxh:86 bxle:87 lctl:b7 stctl:b6 mvcle:a8 clcle:a9 trace:99 sigp:ae" },
    .{ .rs1, "sll:89 srl:88 sla:8b sra:8a slda:8f sldl:8d srda:8e srdl:8c" },
    .{ .rsy, "stmg:eb24 lmg:eb04 stmy:eb90 lmy:eb98 stmh:eb26 lmh:eb96 stamy:eb9b lamy:eb9a sllg:eb0d srlg:eb0c slag:eb0b srag:eb0a rllg:eb1c rll:eb1d sllk:ebdf srlk:ebde slak:ebdd srak:ebdc " ++
        "csg:eb30 csy:eb14 cdsg:eb3e cdsy:eb31 icmy:eb81 icmh:eb80 stcmy:eb2d stcmh:eb2c clmy:eb21 clmh:eb20 bxhg:eb44 bxleg:eb45 lctlg:eb2f stctg:eb25 tracg:eb0f mvclu:eb8e clclu:eb8f " ++
        "laa:ebf8 laag:ebe8 laal:ebfa laalg:ebea lan:ebf4 lang:ebe4 lao:ebf6 laog:ebe6 lax:ebf7 laxg:ebe7 ecag:eb4c" },
    .{ .rsy_m, "loc:ebf2 locg:ebe2 locfh:ebe0 stoc:ebf3 stocg:ebe3 stocfh:ebe1 clt:eb23 clgt:eb2b" },
    .{ .si, "mvi:92 ni:94 cli:95 oi:96 xi:97 tm:91 stnsm:ac stosm:ad mc:af" },
    .{ .siy, "mviy:eb52 niy:eb54 cliy:eb55 oiy:eb56 xiy:eb57 tmy:eb51 asi:eb6a agsi:eb7a alsi:eb6e algsi:eb7e" },
    .{ .siy1, "lpswey:eb71" },
    .{ .sil, "mvhhi:e544 mvhi:e54c mvghi:e548 chhsi:e554 chsi:e55c cghsi:e558" },
    .{ .sil_u, "clhhsi:e555 clfhsi:e55d clghsi:e559 tbegin:e560 tbeginc:e561" },
    .{ .s, "stfle:b2b0 stfl:b2b1 stck:b205 stcke:b278 stckf:b27c sck:b204 sckc:b206 stckc:b207 spt:b208 stpt:b209 stfpc:b29c lfpc:b29d srnm:b299 srnmb:b2b8 srnmt:b2b9 " ++
        "spka:b20a spx:b210 stpx:b211 stap:b212 stidp:b202 sac:b219 sacf:b279 stsi:b27d lpswe:b2b2 lpsw:82 ssm:80 stcrw:b239 stcps:b23a msch:b232 stsch:b234 ssch:b233 tsch:b235 tabort:b2fc ts:93" },
    .{ .ss, "mvc:d2 clc:d5 nc:d4 oc:d6 xc:d7 tr:dc trt:dd trtr:d0 mvn:d1 mvz:d3 mvcin:e8 ed:de edmk:df unpka:ea" },
    .{ .ss_a, "pack:f2 unpk:f3 ap:fa sp:fb mp:fc dp:fd zap:f8 cp:f9 mvo:f1" },
    .{ .sse, "mvcdk:e50f mvcsk:e50e mvcrl:e50a tprot:e501 lasp:e500 strag:e502" },
    .{ .i, "svc:0a" },
    .{ .fixed, "nop:47000000 pr:0101 upt:0102 ptlb:b20d0000 sam24:010c sam31:010d sam64:010e tend:b2f80000 ipk:b20b0000 csch:b2300000 hsch:b2310000 rsch:b2380000 xsch:b2760000 sckpf:0107 trap2:01ff ptff:0104" },
};

/// The conditions of jumps, and their masks.
const conditions = [_]struct { []const u8, u4 }{
    .{ "o", 1 },    .{ "h", 2 },   .{ "p", 2 },  .{ "nle", 3 }, .{ "l", 4 },   .{ "m", 4 },  .{ "nhe", 5 },
    .{ "lh", 6 },   .{ "ne", 7 },  .{ "nz", 7 }, .{ "e", 8 },   .{ "z", 8 },   .{ "nlh", 9 }, .{ "he", 10 },
    .{ "nl", 11 },  .{ "nm", 11 }, .{ "le", 12 }, .{ "nh", 13 }, .{ "np", 13 }, .{ "no", 14 },
};
fn condition(w: []const u8) ?u4 {
    for (&conditions) |c| if (eql(u8, c[0], w)) return c[1];
    return null;
}

const Found = struct { f: F, op: u32, digits: u32 };
fn find(w: []const u8) ?Found {
    if (w.len == 0) return null;
    for (&table) |*t| {
        const s = t[1];
        var i: usize = 0;
        while (std.mem.indexOfPos(u8, s, i, w)) |at| {
            i = at + w.len;
            if ((at != 0 and s[at - 1] != ' ') or i >= s.len or s[i] != ':') continue;
            var op: u32 = 0;
            const first = i + 1;
            i = first;
            while (i < s.len and s[i] != ' ') : (i += 1) op = (op << 4) | (std.fmt.charToDigit(s[i], 16) catch return null);
            return .{ .f = t[0], .op = op, .digits = @intCast(i - first) };
        }
    }
    return null;
}

pub fn small(w: []const u8, last: u32) ?u32 {
    if (w.len == 0 or w.len > 2 or (w.len == 2 and w[0] == '0')) return null;
    const n = std.fmt.parseInt(u32, w, 10) catch return null;
    return if (n <= last) n else null;
}
/// r2, f0, a1, c0
pub fn register(w: []const u8) ?u32 {
    if (w.len < 2) return null;
    return switch (w[0]) {
        'r', 'f', 'a', 'c' => small(w[1..], 15),
        else => null,
    };
}
const float_dwarf = [16]u8{ 16, 20, 17, 21, 18, 22, 19, 23, 24, 28, 25, 29, 26, 30, 27, 31 };
/// The number DWARF has for it.
pub fn dwarf(w: []const u8) ?u32 {
    if (w.len > 1 and w[0] == 'v') {
        const n = beyond.number(w) orelse return null;
        return if (n < 16) float_dwarf[n] else beyond.dwarf(n);
    }
    const n = register(w) orelse return null;
    return switch (w[0]) {
        'r' => n,
        'f' => float_dwarf[n],
        'a' => 48 + n,
        else => 32 + n,
    };
}

pub const Inst = struct {
    a: *Asm,
    l: *Lex,
    first: bool = true,

    pub fn comma(i: *Inst) Error!void {
        if (i.first) {
            i.first = false;
            return;
        }
        if (!i.l.eat(',')) return i.a.fail("an operand is missing", .{});
    }
    pub fn more(i: *Inst) bool {
        return if (i.first) !i.l.done() else i.l.peek() == ',';
    }
    pub fn reg(i: *Inst) Error!u64 {
        try i.comma();
        return i.bareReg();
    }
    pub fn bareReg(i: *Inst) Error!u64 {
        if (i.l.eat('%')) {
            const w = i.l.word();
            return register(w) orelse return i.a.fail("not a register: '%{s}'", .{w});
        }
        const v = try i.a.absolute(i.l);
        if (v < 0 or v > 15) return i.a.fail("there is no register {d}", .{v});
        return @intCast(v);
    }
    pub fn number(i: *Inst, min: i64, max: i64) Error!u64 {
        try i.comma();
        const v = try i.a.absolute(i.l);
        if (v < min or v > max) return i.a.fail("{d} is not between {d} and {d}", .{ v, min, max });
        return @bitCast(v);
    }
    pub fn mask(i: *Inst) Error!u64 {
        return i.number(0, 15);
    }
    pub fn maybe(i: *Inst, max: i64) Error!u64 {
        return if (i.more()) i.number(0, max) else 0;
    }

    /// `two`: both registers are there.
    pub const Address = struct { e: u32, x: u64 = 0, b: u64 = 0, len: ?i64 = null, two: bool = false };
    /// What stands in front of the registers of an address.
    pub fn displacement(i: *Inst) Error!u32 {
        const l = i.l;
        // (%r2) alone
        const bare = l.peek() == '(' and blk: {
            const save = l.i;
            l.i += 1;
            const c = l.peek();
            l.i = save;
            break :blk c == '%';
        };
        return if (bare) i.a.constant(0) else i.a.expr(l);
    }
    /// d(x,b), d(b), d; `length`: d(l,b) with a number for l.
    pub fn address(i: *Inst, index: bool, length: bool) Error!Address {
        try i.comma();
        const a = i.a;
        const l = i.l;
        var r: Address = .{ .e = undefined };
        r.e = try i.displacement();
        if (!l.eat('(')) {
            if (length) return a.fail("a length is missing", .{});
            return r;
        }
        if (length) {
            r.len = try a.absolute(l);
            if (l.eat(',')) r.b = try i.bareReg();
        } else if (l.eat(',')) {
            r.b = try i.bareReg();
        } else {
            r.b = try i.bareReg();
            if (l.eat(',')) {
                if (!index) return a.fail("this instruction has no index register", .{});
                r.x = r.b;
                r.two = true;
                r.b = try i.bareReg();
            }
        }
        if (!l.eat(')')) return a.fail("missing ')'", .{});
        return r;
    }
    /// `len` bytes, the last one at the bottom of `w`.
    pub fn emit(i: *Inst, w: u64, len: u32) Error!void {
        try i.a.int(w, len);
    }
    /// Twelve bits or twenty at the place `at` of the instruction that was just written.
    pub fn distance(i: *Inst, e: u32, long: bool) Error!u64 {
        const v = try i.a.eval(e);
        if (!v.isConst()) return 0;
        if (long) {
            if (v.off < -0x8_0000 or v.off > 0x7_ffff) return i.a.fail("{d} does not fit in 20 bits", .{v.off});
        } else if (v.off < 0 or v.off > 0xfff) return i.a.fail("{d} does not fit in 12 bits", .{v.off});
        return @as(u64, @bitCast(v.off)) & 0xf_ffff;
    }
    /// What the linker has to do there; `back`: how far before the end of the instruction.
    pub fn far(i: *Inst, e: u32, long: bool, back: u32) Error!void {
        if ((try i.a.eval(e)).isConst()) return;
        try i.a.fixup(if (long) .z_disp20 else .z_disp12, back, e, 0, 0);
    }
    /// 16 or 32 bits that may name a symbol, at the end of the instruction or `behind` before it.
    fn constant(i: *Inst, w: u64, len: u32, bits: u6, shift: u6, sign: bool) Error!void {
        try i.comma();
        const e = try i.a.expr(i.l);
        return i.withConstant(w, len, bits, shift, sign, e);
    }
    fn withConstant(i: *Inst, w: u64, len: u32, bits: u6, shift: u6, sign: bool, e: u32) Error!void {
        const v = try i.a.eval(e);
        if (v.isConst()) {
            // As the other assemblers do, either way of writing the bits of a small one is right.
            const most = @as(i64, 1) << bits;
            const least = if (sign or bits > 8) -(most >> 1) else 0;
            const top = if (sign) (most >> 1) - 1 else most - 1;
            if (v.off < least or v.off > top) return i.a.fail("{d} does not fit in {d} bits", .{ v.off, bits });
            return i.emit(w | ((@as(u64, @bitCast(v.off)) & (@as(u64, @intCast(most)) - 1)) << shift), len);
        }
        if (bits < 16) return i.a.fail("a number is needed", .{});
        try i.emit(w, len);
        try i.a.fixup(if (bits == 32) .z_imm32 else .z_imm16, (shift + bits) / 8, e, 0, 0);
    }
    /// The distance to a label, halved.
    fn label(i: *Inst, w: u64, len: u32, long: bool, back: u32) Error!void {
        try i.comma();
        const a = i.a;
        const e = try a.expr(i.l);
        try i.emit(w, len);
        // Counted from the beginning of the instruction.
        const from: i32 = @intCast(len - back);
        try a.fixup(if (long) .z_pc32dbl else .z_pc16dbl, back, e, from, 0);
        try i.marker(len);
    }
    /// `brasl %r14,__tls_get_offset@PLT:tls_gdcall:x` and the like, for a linker that makes it faster.
    fn marker(i: *Inst, len: u32) Error!void {
        const l = i.l;
        if (!l.eat(':')) return;
        const w = l.word();
        const kind: u32 = if (eql(u8, w, "tls_load")) 37 else if (eql(u8, w, "tls_gdcall")) 38 else if (eql(u8, w, "tls_ldcall")) 39 else return i.a.fail("unknown operator ':{s}'", .{w});
        if (!l.eat(':')) return i.a.fail("missing ':' after '{s}'", .{w});
        const e = try i.a.expr(l);
        const f = i.a.chains.at(i.a.cur).last;
        _ = try i.a.fixups.add(&i.a.arena, .{ .frag = f, .at = i.a.frags.at(f).len - len, .kind = .raw, .aux32 = kind, .expr = e, .line = i.a.line });
    }
};

/// Two pieces of a distance of 20 bits where `rxy` and the like have them.
pub fn split(d: u64) u64 {
    return ((d & 0xfff) << 16) | (((d >> 12) & 0xff) << 8);
}

pub fn instruction(a: *Asm, name: []const u8, l: *Lex) Error!void {
    var buf: [16]u8 = undefined;
    if (name.len > buf.len) return a.unsupported("unknown instruction '{s}'", .{name});
    for (buf[0..name.len], name) |*o, c| o.* = std.ascii.toLower(c);
    const w: []const u8 = buf[0..name.len];
    var i: Inst = .{ .a = a, .l = l };
    // brasl %r14,x and 80 others have a plain name.
    if (find(w)) |r| {
        if (r.op != 0) {
            try one(&i, r, null);
            return finish(&i, name);
        }
    }
    if (beyond.find(w)) |r| {
        try beyond.instruction(&i, r);
        return finish(&i, name);
    }
    // jnop, jgnop, jlnop: to nowhere. jlu is jg.
    if (w[0] == 'j' and std.mem.endsWith(u8, w, "nop")) {
        if (w.len == 4) {
            try i.label(0xa704_0000, 4, false, 2);
            return finish(&i, name);
        }
        if (w.len == 5 and (w[1] == 'g' or w[1] == 'l')) {
            try i.label(0xc004_0000_0000, 6, true, 4);
            return finish(&i, name);
        }
    }
    if (eql(u8, w, "jlu")) {
        try i.label(0xc0f4_0000_0000, 6, true, 4);
        return finish(&i, name);
    }
    // j, jne, jg, jgne, jlne; bne 0(%r2)
    if (w[0] == 'j') {
        const long = w.len > 1 and (w[1] == 'g' or (w[1] == 'l' and w.len > 2 and condition(w[1..]) == null));
        const skip: usize = if (long) 2 else 1;
        const c = w[skip..];
        if (if (c.len == 0) @as(?u4, 15) else condition(c)) |m| {
            if (long) try i.label(0xc004_0000_0000 | (@as(u64, m) << 36), 6, true, 4) else try i.label(0xa704_0000 | (@as(u64, m) << 20), 4, false, 2);
            return finish(&i, name);
        }
    }
    if (w[0] == 'b') {
        if (if (w.len == 1) @as(?u4, 15) else condition(w[1..])) |m| {
            const r = try i.address(true, false);
            const d = try i.distance(r.e, false);
            try i.emit(0x4700_0000 | (@as(u64, m) << 20) | (r.x << 16) | (r.b << 12) | d, 4);
            try i.far(r.e, false, 2);
            return finish(&i, name);
        }
    }
    // cgrjne, locgre, cijhe: a condition behind the name.
    var n = @min(w.len - 1, 3);
    while (n > 0) : (n -= 1) {
        const m = condition(w[w.len - n ..]) orelse continue;
        const r = find(w[0 .. w.len - n]) orelse continue;
        // Two numbers that are compared are never unordered, which the lowest bit stands for.
        var compares = false;
        switch (r.f) {
            .rie_a, .rie_a_u, .rie_b, .rie_c, .rie_c_u => compares = true,
            .rie_g => {},
            .rsy_m => compares = w[0] == 'c',
            .rrf_a => if (!std.mem.startsWith(u8, w, "sel")) continue,
            .rrf_c => {
                if (w[0] == 't' or w[0] == 'p' or w[1] == 'u') continue;
                compares = w[0] == 'c';
            },
            else => continue,
        }
        if (compares and (m == 1 or m == 14)) continue;
        try one(&i, r, if (compares) m & 14 else m);
        return finish(&i, name);
    }
    return a.unsupported("unknown instruction '{s}'", .{name});
}
fn finish(i: *Inst, name: []const u8) Error!void {
    if (!i.l.done()) return i.a.fail("unexpected '{s}' after the operands of '{s}'", .{ i.l.rest(), name });
}

/// `m`: the condition, if the name has it.
fn one(i: *Inst, r: Found, m: ?u4) Error!void {
    const a = i.a;
    const op: u64 = r.op;
    // Opcodes of two bytes as the first and the last of six.
    const ends = ((op >> 8) << 40) | (op & 0xff);
    const high = op << 16;
    switch (r.f) {
        .rr => return i.emit((op << 8) | (try i.reg() << 4) | try i.reg(), 2),
        .rr_m => return i.emit((op << 8) | (try i.mask() << 4) | try i.reg(), 2),
        .rr1 => return i.emit((op << 4) | (if (i.more() or op != 0x070) try i.reg() else 0), 2),
        .rre => {
            if (r.digits == 5) return i.emit(op << 12, 4);
            if (r.digits == 2) return i.emit((op << 8) | (try i.reg() << 4) | try i.reg(), 2);
            const x = try i.reg();
            // epsw does without the second.
            const y = if (op == 0xb98d and !i.more()) 0 else try i.reg();
            return i.emit(high | (x << 4) | y, 4);
        },
        .rre1 => return i.emit(high | (try i.reg() << 4), 4),
        .rrf_a => {
            const x = try i.reg();
            const y = try i.reg();
            const z = try i.reg();
            return i.emit(high | (z << 12) | ((m orelse try i.maybe(15)) << 8) | (x << 4) | y, 4);
        },
        .rrf_b => {
            const x = try i.reg();
            const z = try i.reg();
            const y = try i.reg();
            return i.emit(high | (z << 12) | (try i.maybe(15) << 8) | (x << 4) | y, 4);
        },
        .rrf_c => {
            const x = try i.reg();
            const y = try i.reg();
            return i.emit(high | ((m orelse try i.maybe(15)) << 12) | (x << 4) | y, 4);
        },
        .rrf_e => {
            const x = try i.reg();
            const z = try i.mask();
            const y = try i.reg();
            return i.emit(high | (z << 12) | (try i.maybe(15) << 8) | (x << 4) | y, 4);
        },
        .rrd => {
            const x = try i.reg();
            const z = try i.reg();
            return i.emit(high | (x << 12) | (z << 4) | try i.reg(), 4);
        },
        .ri, .ri_u => {
            const w = ((op >> 4) << 24) | ((op & 15) << 16) | (try i.reg() << 20);
            return i.constant(w, 4, 16, 0, r.f == .ri);
        },
        .ri_b, .ri_c => {
            const x = if (r.f == .ri_b) try i.reg() else try i.mask();
            return i.label(((op >> 4) << 24) | ((op & 15) << 16) | (x << 20), 4, false, 2);
        },
        .ril, .ril_u => {
            const w = ((op >> 4) << 40) | ((op & 15) << 32) | (try i.reg() << 36);
            return i.constant(w, 6, 32, 0, r.f == .ril);
        },
        .ril_b, .ril_c => {
            const x = if (r.f == .ril_b) try i.reg() else try i.mask();
            return i.label(((op >> 4) << 40) | ((op & 15) << 32) | (x << 36), 6, true, 4);
        },
        .rie_a, .rie_a_u => {
            const x = try i.reg();
            try i.comma();
            const e = try a.expr(i.l);
            const z = m orelse try i.mask();
            return i.withConstant(ends | (x << 36) | (z << 12), 6, 16, 16, r.f == .rie_a, e);
        },
        .rie_b => {
            const x = try i.reg();
            const y = try i.reg();
            const z = m orelse try i.mask();
            return i.label(ends | (x << 36) | (y << 32) | (z << 12), 6, false, 4);
        },
        .rie_c, .rie_c_u => {
            const x = try i.reg();
            const y = if (r.f == .rie_c) try i.number(-128, 127) else try i.number(0, 255);
            const z = m orelse try i.mask();
            return i.label(ends | (x << 36) | (z << 32) | ((y & 0xff) << 8), 6, false, 4);
        },
        .rie_d => {
            const x = try i.reg();
            return i.constant(ends | (x << 36) | (try i.reg() << 32), 6, 16, 16, true);
        },
        .rie_e => {
            const x = try i.reg();
            return i.label(ends | (x << 36) | (try i.reg() << 32), 6, false, 4);
        },
        .rsi => {
            const x = try i.reg();
            return i.label((op << 24) | (x << 20) | (try i.reg() << 16), 4, false, 2);
        },
        .rie_f => {
            const x = try i.reg();
            const y = try i.reg();
            const from = try i.number(0, 255);
            const to = try i.number(0, 255);
            return i.emit(ends | (x << 36) | (y << 32) | (from << 24) | (to << 16) | (try i.maybe(63) << 8), 6);
        },
        .rie_g => {
            const x = try i.reg();
            try i.comma();
            const e = try a.expr(i.l);
            const z = m orelse try i.mask();
            return i.withConstant(ends | (x << 36) | (z << 32), 6, 16, 16, true, e);
        },
        .rx, .rx_m => {
            const x = if (r.f == .rx) try i.reg() else try i.mask();
            const y = try i.address(true, false);
            try i.emit((op << 24) | (x << 20) | (y.x << 16) | (y.b << 12) | try i.distance(y.e, false), 4);
            return i.far(y.e, false, 2);
        },
        .rxy, .rxy_m => {
            const x = if (r.f == .rxy) try i.reg() else try i.mask();
            const y = try i.address(true, false);
            try i.emit(ends | (x << 36) | (y.x << 32) | (y.b << 28) | split(try i.distance(y.e, true)), 6);
            try i.far(y.e, true, 4);
            return i.marker(6);
        },
        .rxe => {
            const x = try i.reg();
            const y = try i.address(true, false);
            try i.emit(ends | (x << 36) | (y.x << 32) | (y.b << 28) | (try i.distance(y.e, false) << 16), 6);
            return i.far(y.e, false, 4);
        },
        .rxf => {
            const x = try i.reg();
            const z = try i.reg();
            const y = try i.address(true, false);
            try i.emit(ends | (z << 36) | (y.x << 32) | (y.b << 28) | (try i.distance(y.e, false) << 16) | (x << 12), 6);
            return i.far(y.e, false, 4);
        },
        .rs, .rs1 => {
            const x = try i.reg();
            const z = if (r.f == .rs) try i.reg() else 0;
            const y = try i.address(false, false);
            try i.emit((op << 24) | (x << 20) | (z << 16) | (y.b << 12) | try i.distance(y.e, false), 4);
            return i.far(y.e, false, 2);
        },
        .rsy, .rsy_m => {
            const x = try i.reg();
            var z: u64 = 0;
            if (r.f == .rsy) z = try i.reg();
            const y = try i.address(false, false);
            if (r.f == .rsy_m) z = m orelse try i.mask();
            try i.emit(ends | (x << 36) | (z << 32) | (y.b << 28) | split(try i.distance(y.e, true)), 6);
            return i.far(y.e, true, 4);
        },
        .si => {
            const y = try i.address(false, false);
            try i.emit((op << 24) | ((try i.number(-128, 255) & 0xff) << 16) | (y.b << 12) | try i.distance(y.e, false), 4);
            return i.far(y.e, false, 2);
        },
        .siy, .siy1 => {
            const y = try i.address(false, false);
            const z = if (r.f == .siy) try i.number(-128, 255) & 0xff else 0;
            try i.emit(ends | (z << 32) | (y.b << 28) | split(try i.distance(y.e, true)), 6);
            return i.far(y.e, true, 4);
        },
        .sil, .sil_u => {
            const y = try i.address(false, false);
            const d = try i.distance(y.e, false);
            if (!(try a.eval(y.e)).isConst()) return a.fail("a number is needed", .{});
            return i.constant((op << 32) | (y.b << 28) | (d << 16), 6, 16, 0, r.f == .sil);
        },
        .s => {
            const y = try i.address(false, false);
            const d = try i.distance(y.e, false);
            try i.emit((if (r.digits == 2) op << 24 else high) | (y.b << 12) | d, 4);
            return i.far(y.e, false, 2);
        },
        .ss, .ss_a => {
            const y = try i.address(false, true);
            const z = try i.address(false, r.f == .ss_a);
            const max: i64 = if (r.f == .ss) 256 else 16;
            // 0 is written as 1, which it is to the processor.
            const n = @max(y.len.?, 1) - 1;
            if (n < 0 or n >= max) return a.fail("a length of {d} is not possible", .{y.len.?});
            var len: u64 = @intCast(n);
            if (r.f == .ss_a) {
                const k = @max(z.len.?, 1) - 1;
                if (k >= 16) return a.fail("a length of {d} is not possible", .{z.len.?});
                len = (len << 4) | @as(u64, @intCast(k));
            }
            try i.emit((op << 40) | (len << 32) | (y.b << 28) | (try i.distance(y.e, false) << 16) | (z.b << 12) | try i.distance(z.e, false), 6);
            try i.far(y.e, false, 4);
            return i.far(z.e, false, 2);
        },
        .sse => {
            const y = try i.address(false, false);
            const z = try i.address(false, false);
            try i.emit((op << 32) | (y.b << 28) | (try i.distance(y.e, false) << 16) | (z.b << 12) | try i.distance(z.e, false), 6);
            try i.far(y.e, false, 4);
            return i.far(z.e, false, 2);
        },
        .i => return i.emit((op << 8) | try i.number(0, 255), 2),
        .fixed => {
            // nop 0(%r2)
            if (op == 0x4700_0000 and i.more()) {
                const y = try i.address(true, false);
                return i.emit(op | (y.x << 16) | (y.b << 12) | try i.distance(y.e, false), 4);
            }
            return i.emit(op, r.digits / 2);
        },
    }
}

pub fn directive(a: *Asm, w: []const u8, l: *Lex) Error!bool {
    // What the processor can do, and which mode it is in: nothing here depends on that.
    if (eql(u8, w, ".machine") or eql(u8, w, ".machinemode")) {
        _ = l.rest();
        return true;
    }
    // .insn ril,0xc00000000000,%r1,x: the formats that compilers and libraries use.
    if (eql(u8, w, ".insn")) {
        const f = l.word();
        if (!l.eat(',')) return a.fail("missing ',' after the format", .{});
        const op: u64 = @bitCast(try a.absolute(l));
        var i: Inst = .{ .a = a, .l = l, .first = false };
        try insn(&i, f, op);
        try finish(&i, ".insn");
        return true;
    }
    return false;
}
fn insn(i: *Inst, f: []const u8, op: u64) Error!void {
    if (eql(u8, f, "e")) return i.emit(op, 2);
    if (eql(u8, f, "rr")) return i.emit(op | (try i.reg() << 4) | try i.reg(), 2);
    if (eql(u8, f, "rre")) return i.emit(op | (try i.reg() << 4) | try i.reg(), 4);
    if (eql(u8, f, "rrf")) {
        const x = try i.reg();
        const z = try i.reg();
        const y = try i.reg();
        return i.emit(op | (z << 12) | (try i.maybe(15) << 8) | (x << 4) | y, 4);
    }
    if (eql(u8, f, "ri")) return i.constant(op | (try i.reg() << 20), 4, 16, 0, true);
    if (eql(u8, f, "ril")) return i.label(op | (try i.reg() << 36), 6, true, 4);
    if (eql(u8, f, "rilu")) return i.constant(op | (try i.reg() << 36), 6, 32, 0, false);
    if (eql(u8, f, "rx")) {
        const x = try i.reg();
        const y = try i.address(true, false);
        return i.emit(op | (x << 20) | (y.x << 16) | (y.b << 12) | try i.distance(y.e, false), 4);
    }
    if (eql(u8, f, "rxy")) {
        const x = try i.reg();
        const y = try i.address(true, false);
        return i.emit(op | (x << 36) | (y.x << 32) | (y.b << 28) | split(try i.distance(y.e, true)), 6);
    }
    if (eql(u8, f, "rs")) {
        const x = try i.reg();
        const z = try i.reg();
        const y = try i.address(false, false);
        return i.emit(op | (x << 20) | (z << 16) | (y.b << 12) | try i.distance(y.e, false), 4);
    }
    if (eql(u8, f, "rsy")) {
        const x = try i.reg();
        const z = try i.reg();
        const y = try i.address(false, false);
        return i.emit(op | (x << 36) | (z << 32) | (y.b << 28) | split(try i.distance(y.e, true)), 6);
    }
    if (eql(u8, f, "s")) {
        const y = try i.address(false, false);
        return i.emit(op | (y.b << 12) | try i.distance(y.e, false), 4);
    }
    if (beyond.format(f)) |form| return beyond.run(i, form, beyond.code(f, op << @as(u6, if (op >> 32 != 0) 0 else 16)));
    return i.a.unsupported("the format '{s}' of .insn is not supported", .{f});
}

/// `bcr 0,%r7` as often as it fits; code has an even length.
pub fn nops(b: []u8) void {
    @memset(b, 7);
    if (b.len & 1 != 0) b[0] = 0;
}

pub fn relocation(a: *Asm, kind: Fix, mod: Mod) Error!Asm.Relocation {
    const k: ?u32 = switch (kind) {
        .z_pc16dbl => switch (mod) {
            .none => 17,
            .plt => 18,
            else => null,
        },
        .z_pc32dbl => switch (mod) {
            .none => 19,
            .plt => 20,
            .gotpc => 21,
            .gotent => 26,
            .gotplt => 33,
            .indntpoff => 49,
            else => null,
        },
        .z_disp12 => switch (mod) {
            .none => 2,
            .got => 6,
            .gotplt => 29,
            .gotntpoff => 42,
            else => null,
        },
        .z_disp20 => switch (mod) {
            .none => 57,
            .got => 58,
            .gotplt => 59,
            .gotntpoff => 60,
            else => null,
        },
        .z_imm16 => switch (mod) {
            .none => 3,
            .got => 15,
            .gotoff => 27,
            .gotplt => 30,
            .pltoff => 34,
            else => null,
        },
        .z_imm32 => switch (mod) {
            .none => 4,
            .got => 7,
            .gotoff => 13,
            .gotplt => 31,
            .pltoff => 35,
            else => null,
        },
        else => null,
    };
    return .{ .kind = k orelse return a.unsupported("there is no relocation for this value here", .{}), .by_symbol = mod != .none };
}
pub fn dataReloc(a: *Asm, kind: Fix, mod: Mod) Error!u32 {
    const k: ?u32 = switch (kind) {
        .d8 => if (mod == .none) 1 else null,
        .d16 => if (mod == .none) 3 else null,
        .p16 => if (mod == .none) 16 else null,
        .d32 => switch (mod) {
            .none => 4,
            .got => 7,
            .plt => 8,
            .gotoff => 13,
            .gotplt => 31,
            .pltoff => 35,
            else => null,
        },
        .p32 => switch (mod) {
            .none => 5,
            .gotpc => 14,
            .plt => 8,
            else => null,
        },
        .d64 => switch (mod) {
            .none => 22,
            .got => 24,
            .gotoff => 28,
            .gotplt => 32,
            .pltoff => 36,
            .tlsgd => 41,
            .gotntpoff => 44,
            .tlsldm => 46,
            .indntpoff => 48,
            .ntpoff => 51,
            .dtpoff => 53,
            .dtpmod => 54,
            else => null,
        },
        .p64 => switch (mod) {
            .none => 23,
            .plt => 25,
            else => null,
        },
        else => null,
    };
    return k orelse a.unsupported("there is no relocation for this value", .{});
}

/// A number that turned out to be known.
pub fn patch(a: *Asm, f: *const Fixup, b: []u8, x: i64, mod: Mod) Error!void {
    if (mod != .none and mod != .plt) return a.fail("this needs a symbol from outside", .{});
    const u: u64 = @bitCast(x);
    switch (f.kind) {
        .z_pc16dbl => {
            if (x & 1 != 0 or x < -0x1_0000 or x > 0xffff) return a.fail("the target is too far away or not even", .{});
            std.mem.writeInt(u16, b[0..2], @truncate(u >> 1), .big);
        },
        .z_pc32dbl => {
            if (x & 1 != 0 or x < -0x1_0000_0000 or x > 0xffff_ffff) return a.fail("the target is too far away or not even", .{});
            std.mem.writeInt(u32, b[0..4], @truncate(u >> 1), .big);
        },
        .z_imm16 => {
            if (x < -0x8000 or x > 0xffff) return a.fail("{d} does not fit in 16 bits", .{x});
            std.mem.writeInt(u16, b[0..2], @truncate(u), .big);
        },
        .z_imm32 => {
            if (x < -0x8000_0000 or x > 0xffff_ffff) return a.fail("{d} does not fit in 32 bits", .{x});
            std.mem.writeInt(u32, b[0..4], @truncate(u), .big);
        },
        .z_disp12 => {
            if (x < 0 or x > 0xfff) return a.fail("{d} does not fit in 12 bits", .{x});
            b[0] = (b[0] & 0xf0) | @as(u8, @truncate(u >> 8));
            b[1] = @truncate(u);
        },
        .z_disp20 => {
            if (x < -0x8_0000 or x > 0x7_ffff) return a.fail("{d} does not fit in 20 bits", .{x});
            b[0] = (b[0] & 0xf0) | @as(u8, @truncate((u >> 8) & 15));
            b[1] = @truncate(u);
            b[2] = @truncate(u >> 12);
        },
        else => return a.fail("the value cannot be put here", .{}),
    }
}

test "every name once" {
    for (&table) |*t| {
        var it = std.mem.tokenizeScalar(u8, t[1], ' ');
        while (it.next()) |x| {
            const at = std.mem.indexOfScalar(u8, x, ':').?;
            const r = find(x[0..at]).?;
            try std.testing.expectEqual(t[0], r.f);
            try std.testing.expectEqual(try std.fmt.parseInt(u32, x[at + 1 ..], 16), r.op);
        }
    }
}
