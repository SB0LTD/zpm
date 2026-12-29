#!/usr/bin/env python3
"""Writes src/assembler/x86_table.sig.

    python tools/gen_x86_table.py <sig>/src/codegen/x86_64/encodings.zon src/assembler/x86_table.sig

The rows come from the encoding table of the compiler (MIT); those it lacks are added below.
"""
import collections
import re
import sys

ROW = re.compile(r"""\.\{\s*\.(@"[^"]+"|\w+)\s*,\s*\.(\w+)\s*,\s*\.\{([^}]*)\}\s*,\s*\.\{([^}]*)\}\s*,\s*(\d+)\s*,\s*\.(\w+)\s*,\s*\.(@"[^"]+"|\w+)\s*\}""")


def load(path):
    d = collections.OrderedDict()
    count = 0
    for m in ROW.finditer(re.sub(r"//.*", "", open(path, encoding="utf-8").read())):
        name, en, ops, opc, ext, mode, feat = m.groups()
        ops = ",".join(x.strip().lstrip(".") for x in ops.split(",") if x.strip())
        opc = "".join("%02x" % int(x, 0) for x in opc.split(",") if x.strip())
        d.setdefault(name.replace('@"', "").strip('"'), []).append((en, ops, opc, ext, mode, feat.replace('@"', "").strip('"')))
        count += 1
    if count < 1900:
        sys.exit("only %d rows: has the format changed?" % count)
    return d


d = load(sys.argv[1])
R=collections.defaultdict(list)
def add(m,en,ops,opc,ext=0,mode='none',only=''):
    R[m].append((en,ops,opc.replace(' ','').lower(),int(ext),mode,only))
for m,rows in d.items():
    for en,ops,opc,ext,mode,feat in rows:
        if mode in('rex','rex_short'): continue
        only='32' if feat.endswith('32bit') else '64' if feat.endswith('64bit') else ''
        if feat in('32bit','64bit'): pass
        ops=ops.replace('mrip8','m8').replace('m1,','m1,')
        if m in('push',): continue
        if m in('popf','popfd','popfq','pushfq','xlat','xlatb','bound','cwd','popcnt_','ins','outs','movs','cmps','stos','lods','scas','rdpid','invpcid') : 
            if m not in('rdpid','invpcid'): continue
        if m=='pop' and '64' in ops: only='64'
        if m in('call','jmp') and ops=='rel32': continue
        if m=='jmp': only='64'
        if en=='d' and m[0]=='j' : 
            if m not in('jcxz','jecxz','jrcxz'): continue
        if m=='lahf' or m=='sahf':
            if only=='32': continue
        if m in('bswap',) and '64' in ops: only='64'
        if en=='rm0' and ops.count(',')==1: ops+=',xmm0'; 
        if (en,ops,opc,int(ext),mode,only) in R[m]: continue
        add(m,en,ops,opc,ext,mode,only)
        if en=='rm0': add(m,'rm',','.join(ops.split(',')[:2]),opc,ext,mode,only)
Z='z'
add('jmp','m','rm32','ff',4,'none','32'); add('jmp','m','rm16','ff',4,'short'); add('call','m','rm16','ff',2,'short')
def z(m,opc,mode='none',only=''): add(m,Z,'',opc,0,mode,only)
# The string instructions with operands are read by x86.sig.
add('push','o','r16','50',0,'short'); add('push','o','r64','50',0,'none','64'); add('push','o','r32','50',0,'none','32')
add('push','m','rm16','ff',6,'short'); add('push','m','rm64','ff',6,'none','64'); add('push','m','rm32','ff',6,'none','32')
add('push','i','imm8s','6a'); add('push','i','imm32s','68',0,'none','64'); add('push','i','imm32','68',0,'none','32')
add('pushw','i','imm8s','6a',0,'short'); add('pushw','i','imm16','68',0,'short'); add('pushw','o','r16','50',0,'short'); add('pushw','m','rm16','ff',6,'short')
add('pop','o','r32','58',0,'none','32'); add('pop','m','rm32','8f',0,'none','32')
z('popfw','9d','short'); z('popf','9d'); z('popfd','9d',only='32'); z('popfq','9d',only='64')
z('pushfw','9c','short'); z('pushf','9c'); z('pushfd','9c',only='32'); 
z('pushfq','9c',only='64'); 
for s,c in(('fs','0fa0'),('gs','0fa8')): add('push',Z,s,c)
for s,c in(('fs','0fa1'),('gs','0fa9')): add('pop',Z,s,c)
for s,c in(('es','06'),('cs','0e'),('ss','16'),('ds','1e')): add('push',Z,s,c,0,'none','32')
for s,c in(('es','07'),('ss','17'),('ds','1f')): add('pop',Z,s,c,0,'none','32')
for m,b in(('inc','40'),('dec','48')):
    add(m,'o','r16',b,0,'short','32'); add(m,'o','r32',b,0,'none','32')
z('xlat','d7'); z('xlatb','d7'); add('bound','rm','r32,m','62',0,'none','32'); add('bound','rm','r16,m','62',0,'short','32')
z('cwd','99','short'); z('pusha','60',only='32'); z('popa','61',only='32'); z('pushad','60',only='32'); z('popad','61',only='32'); z('pushal','60',only='32'); z('popal','61',only='32')
add('ret','i','imm16','c2'); add('lret','i','imm16','ca'); z('lretq','cb','long','64'); z('retf','cb'); z('retfq','cb','long','64'); z('lretw','cb','short')
for s in('16','32','64'): add('nop','m','rm'+s,'0f1f',0,{'16':'short','32':'none','64':'long'}[s])
for n,o in dict(monitor='0f01c8',mwait='0f01c9',monitorx='0f01fa',mwaitx='0f01fb',clzero='0f01fc',rdpru='0f01fd',vmcall='0f01c1',vmlaunch='0f01c2',vmresume='0f01c3',vmxoff='0f01c4',vmfunc='0f01d4',
  vmrun='0f01d8',vmmcall='0f01d9',vmgexit='f30f01d9',vmload='0f01da',vmsave='0f01db',stgi='0f01dc',clgi='0f01dd',skinit='0f01de',invlpga='0f01df',xsetbv='0f01d1',xend='0f01d5',xtest='0f01d6',
  wbinvd='0f09',wbnoinvd='f30f09',getsec='0f37',setssbsy='f30f01e8',saveprevssp='f30f01ea',pconfig='0f01c5',encls='0f01cf',enclu='0f01d7',enclv='0f01c0',femms='0f0e',
  xsusldtrk='f20f01e8',xresldtrk='f20f01e9',invlpgb='0f01fe',tlbsync='0f01ff',tdcall='660f01cc',seamret='660f01cd',seamops='660f01ce',seamcall='660f01cf',rdmsrlist='f20f01c6',wrmsrlist='f30f01c6',wrmsrns='0f01c6',
  erets='f20f01ca',eretu='f30f01ca',psmash='f30f01ff',pvalidate='f20f01ff',rmpupdate='f20f01fe',rmpadjust='f30f01fe').items(): z(n,o)
z('sysretq','0f07','long','64'); z('sysretl','0f07',only='64')
R['sysret']=[]; z('sysret','0f07')
R['sysexit']=[]; z('sysexit','0f35'); z('sysexitl','0f35'); z('sysexitq','0f35','long','64')
for n,o,e in(('xsave','0fae',4),('xrstor','0fae',5),('xsaveopt','0fae',6),('xsavec','0fc7',4),('xsaves','0fc7',5),('xrstors','0fc7',3)):
    add(n,'m','m',o,e); add(n+'64','m','m',o,e,'long','64')
for o in('32','64'):
    w='long' if o=='64' else 'none'; on='64' if o=='64' else ''
    add('ptwrite','m','rm'+o,'f30fae',4,w,on); add('movdiri','mr',f'm{o},r{o}','0f38f9',0,w,on); add('movnti','mr',f'm{o},r{o}','0fc3',0,w,on)
    ww='64' if o=='64' else '32'
    add('vmread','mr',f'rm{o},r{o}','0f78',0,'none',ww); add('vmwrite','rm',f'r{o},rm{o}','0f79',0,'none',ww)
    add('invept','rm',f'r{o},m','660f3880',0,'none',ww); add('invvpid','rm',f'r{o},m','660f3881',0,'none',ww)
    add('movdir64b','rm',f'r{o},m','660f38f8',0,'none',ww)
for n,o,e in(('vmptrld','0fc7',6),('vmclear','660fc7',6),('vmxon','f30fc7',6),('vmptrst','0fc7',7),('rstorssp','f30f01',5)): add(n,'m','m64',o,e)
for n,o,e in(('sgdt','0f01',0),): add(n,'m','m',o,e)
add('prefetch','m','m8','0f0d',0); add('xabort','i','imm8','c6f8')
z('salc','d6',only='32')
for n,o in(('lss','0fb2'),('lfs','0fb4'),('lgs','0fb5')):
    add(n,'rm','r16,m',o,0,'short'); add(n,'rm','r32,m',o); add(n,'rm','r64,m',o,0,'long','64')
for n,o in(('lds','c5'),('les','c4')): add(n,'rm','r32,m',o,0,'none','32')
add('ljmp','m','m','ff',5); add('lcall','m','m','ff',3); add('ljmpq','m','m','ff',5,'long','64'); add('lcallq','m','m','ff',3,'long','64')
add('ffreep','o','st','dfc0'); add('fucomi','o','st','dbe8'); add('fucomip','o','st','dfe8'); add('fcomi','o','st','dbf0'); add('fcomip','o','st','dff0')
z('fucomip','dfe9'); z('fucomi','dbe9'); z('fcomi','dbf1'); z('fcomip','dff1')
z('ud2a','0f0b'); z('ud2b','0fb9'); z('retw','c3','short'); add('retw','i','imm16','c2',0,'short')
# MMX and SSE that the table lacks
def ssei(n,op,mmx=True,avx=True,m38=False):
    o=('0f38' if m38 else '0f')+op
    if mmx: add(n,'rm','mm,mm_m64',o)
    add(n,'rm','xmm,xmm_m128','66'+o)
    if avx:
        add('v'+n,'rvm','xmm,xmm,xmm_m128','66'+o,0,'vex_128_wig'); add('v'+n,'rvm','ymm,ymm,ymm_m256','66'+o,0,'vex_256_wig')
ssei('pavgb','e0'); ssei('pavgw','e3')
mm='packsswb packssdw packuswb paddb paddw paddd paddq paddsb paddsw paddusb paddusw pand pandn pcmpeqb pcmpeqw pcmpeqd pcmpgtb pcmpgtw pcmpgtd pmaddwd pmaxsw pmaxub pminsw pminub pmulhuw pmulhw pmullw pmuludq por psadbw psllw pslld psllq psraw psrad psrlw psrld psrlq psubb psubw psubd psubsb psubsw psubq psubusb psubusw punpckhbw punpckhwd punpckhdq punpcklbw punpcklwd punpckldq pxor pabsb pabsd pabsw phaddw phaddd phaddsw phsubw phsubd phsubsw pmaddubsw pmulhrsw pshufb psignb psignw psignd'.split()
for n in mm:
    got=0
    for en,ops,opc,ext,mode,only in list(R[n]):
        if en=='rm' and ops=='xmm,xmm_m128' and opc.startswith('660f'):
            R[n].append(('rm','mm,mm_m64',opc[2:],0,'none','')); got=1
        if en=='mi' and ops=='xmm,imm8' : R[n].append(('mi','mm,imm8',opc[2:],ext,'none',''))
    if not got: print('no mmx for',n,R[n])
add('palignr','rmi','mm,mm_m64,imm8','0f3a0f'); add('pshufw','rmi','mm,mm_m64,imm8','0f70')
add('movq','rm','mm,mm_m64','0f6f'); add('movq','mr','mm_m64,mm','0f7f'); add('movd','rm','mm,rm32','0f6e'); add('movd','mr','rm32,mm','0f7e')
add('movq','rm','mm,rm64','0f6e',0,'long','64'); add('movq','mr','rm64,mm','0f7e',0,'long','64')
add('movd','rm','xmm,rm64','660f6e',0,'long','64'); add('movd','mr','rm64,xmm','660f7e',0,'long','64'); add('movd','rm','mm,rm64','0f6e',0,'long','64'); add('movd','mr','rm64,mm','0f7e',0,'long','64')
add('movntq','mr','m64,mm','0fe7'); add('maskmovq','rm','mm,mm','0ff7'); add('movdq2q','rm','mm,xmm','f20fd6'); add('movq2dq','rm','xmm,mm','f30fd6')
add('pmovmskb','rm','r32,mm','0fd7'); add('pextrw','rmi','r32,mm,imm8','0fc5'); add('pinsrw','rmi','mm,r32_m16,imm8','0fc4')
for n,o in(('movntps','0f2b'),('movntpd','660f2b'),('movntdq','660fe7')):
    add(n,'mr','m128,xmm',o); add('v'+n,'mr','m128,xmm',o,0,'vex_128_wig'); add('v'+n,'mr','m256,ymm',o,0,'vex_256_wig')
add('movntdqa','rm','xmm,m128','660f382a'); add('vmovntdqa','rm','xmm,m128','660f382a',0,'vex_128_wig'); add('vmovntdqa','rm','ymm,m256','660f382a',0,'vex_256_wig')
add('maskmovdqu','rm','xmm,xmm','660ff7'); add('vmaskmovdqu','rm','xmm,xmm','660ff7',0,'vex_128_wig')
for n,o in(('pcmpestrm','60'),('pcmpestri','61'),('pcmpistrm','62'),('pcmpistri','63')):
    add(n,'rmi','xmm,xmm_m128,imm8','660f3a'+o); add('v'+n,'rmi','xmm,xmm_m128,imm8','660f3a'+o,0,'vex_128_wig')
add('mpsadbw','rmi','xmm,xmm_m128,imm8','660f3a42'); add('vmpsadbw','rvmi','xmm,xmm,xmm_m128,imm8','660f3a42',0,'vex_128_wig'); add('vmpsadbw','rvmi','ymm,ymm,ymm_m256,imm8','660f3a42',0,'vex_256_wig')
for n,o in(('rcp','53'),('rsqrt','52')):
    add(n+'ps','rm','xmm,xmm_m128','0f'+o); add(n+'ss','rm','xmm,xmm_m32','f30f'+o)
    add('v'+n+'ps','rm','xmm,xmm_m128','0f'+o,0,'vex_128_wig'); add('v'+n+'ps','rm','ymm,ymm_m256','0f'+o,0,'vex_256_wig'); add('v'+n+'ss','rvm','xmm,xmm,xmm_m32','f30f'+o,0,'vex_lig_wig')
z('vzeroupper','0f77','vex_128_wig'); z('vzeroall','0f77','vex_256_wig')
for form,b in(('132',0x90),('213',0xa0),('231',0xb0)):
    for n,o in(('vfmaddsub',6),('vfmsubadd',7),('vfmadd',8),('vfmsub',10),('vfnmadd',12),('vfnmsub',14)):
        for t,w in(('ps','w0'),('pd','w1')):
            nm=n+form+t
            if nm not in R:
                add(nm,'rvm','xmm,xmm,xmm_m128','660f38%02x'%(b+o),0,'vex_128_'+w); add(nm,'rvm','ymm,ymm,ymm_m256','660f38%02x'%(b+o),0,'vex_256_'+w)
        if o>=8:
            for t,w,s in(('ss','w0','32'),('sd','w1','64')):
                nm=n+form+t
                if nm not in R: add(nm,'rvm','xmm,xmm,xmm_m'+s,'660f38%02x'%(b+o+1),0,'vex_lig_'+w)
for n,o in(('vpdpbusd','50'),('vpdpbusds','51'),('vpdpwssd','52'),('vpdpwssds','53')):
    add(n,'rvm','xmm,xmm,xmm_m128','660f38'+o,0,'vex_128_w0'); add(n,'rvm','ymm,ymm,ymm_m256','660f38'+o,0,'vex_256_w0')
z('iretl','cf'); z('iretw','cf','short'); z('lret','cb'); z('int1','f1')
add('sidt','m','m','0f01',1); add('sgdtq','m','m','0f01',0); add('sidtq','m','m','0f01',1)
for m in ('lar', 'lsl'):
    R[m] = [(en, ops, opc, ext, 'short' if ops.startswith('r16') else mode, only) for en, ops, opc, ext, mode, only in R[m]]
for n,e in (('sldt',0),('str',1)):
    add(n,'m','r16','0f00',e,'short'); add(n,'m','r32','0f00',e); add(n,'m','r64','0f00',e,'long','64')
# checks
R['sgdt']=[]; add('sgdt','m','m','0f01',0)
R['sidt']=[]; add('sidt','m','m','0f01',1)
OPS=set(); EN=set(); MODE=set()
tot=0
for m in list(R):
    if not R[m]: del R[m]; continue
    seen=[];
    for r in R[m]:
        if r not in seen: seen.append(r)
    R[m]=seen
    for en,ops,opc,ext,mode,only in seen:
        EN.add(en);MODE.add(mode);tot+=1
        for o in ops.split(','):
            if o: OPS.add(o)
        assert len(opc)%2==0 and len(opc)<=10,(m,opc)
print(len(R),'names,',tot,'rows')
names=sorted(R)
ens=sorted(EN)
opl=['none']+sorted(OPS)
out=[]
out.append('''//! The instructions of x86 that x86.sig can encode: for each name the forms it has.
//!
//! Made by tools/gen_x86_table.py from the encoding table of Zig (MIT, src/codegen/x86_64/encodings.zon) and
//! from the forms that table lacks. Change the script, not this file.

/// Which operand goes where: r ModRM.reg, m ModRM.rm, v VEX.vvvv, o the low bits of the opcode, i an
/// immediate, z nowhere, d a jump distance, f and t an absolute address, 1 and c a shift by 1 and by cl.
pub const En = enum(u8) { '''+', '.join(ens)+''' };
pub const Kind = enum(u8) {''')
line='   '
for o in opl:
    if len(line)+len(o)>100: out.append(line); line='   '
    line+=' '+o+','
out.append(line); out.append('};')
out.append('''pub const Mode = enum(u8) { none, short, long, wait, vex_128_w0, vex_128_w1, vex_128_wig, vex_256_w0, vex_256_w1, vex_256_wig, vex_lig_w0, vex_lig_w1, vex_lig_wig, vex_lz_w0, vex_lz_w1, vex_lz_wig };
pub const Only = enum(u8) { any, code32, code64 };
pub const Row = struct {
    en: En,
    ops: [4]Kind,
    len: u8,
    opc: [5]u8,
    ext: u8,
    mode: Mode,
    only: Only,

    pub fn count(r: *const Row) usize {
        for (r.ops, 0..) |o, i| if (o == .none) return i;
        return 4;
    }
};
pub const Name = struct { name: []const u8, first: u16, count: u16 };

fn r(en: En, ops: [4]Kind, len: u8, opc: [5]u8, ext: u8, mode: Mode, only: Only) Row {
    return .{ .en = en, .ops = ops, .len = len, .opc = opc, .ext = ext, .mode = mode, .only = only };
}
''')
rows=[];nm=[]
i=0
for m in names:
    nm.append(f'    .{{ .name = "{m}", .first = {i}, .count = {len(R[m])} }},')
    for en,ops,opc,ext,mode,only in R[m]:
        o=[x for x in ops.split(',') if x]; o+=['none']*(4-len(o))
        b=[f'0x{opc[k:k+2]}' for k in range(0,len(opc),2)]; n=len(b); b+=['0']*(5-n)
        rows.append(f"    .{{ .en = .{en}, .ops = .{{ .{', .'.join(o)} }}, .len = {n}, .opc = .{{ {', '.join(b)} }}, .ext = {ext}, .mode = .{mode}, .only = .{ {'':'any','32':'code32','64':'code64'}[only] } }}, // {m}".replace('. any','.any').replace('. code','.code'))
        i+=1
out=[x for x in out]
s='\n'.join(out)
# no helper needed
s=s[:s.index('\nfn r(en')]
s+='\n\n/// Sorted by name.\npub const names = [_]Name{\n'+'\n'.join(nm)+'\n};\n\npub const rows = [_]Row{\n'+'\n'.join(rows)+'\n};\n'
open(sys.argv[2],'w',newline='\n').write(s)
