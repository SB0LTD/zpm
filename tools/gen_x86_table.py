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
# masks of AVX-512: they have a VEX prefix
for i, (t, m) in enumerate((('w', 'k_m16'), ('b', 'k_m8'), ('q', 'k_m64'), ('d', 'k_m32'))):
    p = '66' if i & 1 else ''; w = '_w1' if i > 1 else '_w0'
    for n, o in (('kand', '41'), ('kandn', '42'), ('kor', '45'), ('kxnor', '46'), ('kxor', '47'), ('kadd', '4a')):
        add(n + t, 'rvm', 'k,k,k', p + '0f' + o, 0, 'vex_256' + w)
    for n, o in (('knot', '44'), ('kortest', '98'), ('ktest', '99')):
        add(n + t, 'rm', 'k,k', p + '0f' + o, 0, 'vex_128' + w)
    add('kmov' + t, 'rm', 'k,' + m, p + '0f90', 0, 'vex_128' + w); add('kmov' + t, 'mr', m[2:] + ',k', p + '0f91', 0, 'vex_128' + w)
    g = 'r64' if t == 'q' else 'r32'; q = 'f2' if i > 1 else p; ww = '_w1' if t == 'q' else '_w0'; on = '64' if t == 'q' else ''
    add('kmov' + t, 'rm', 'k,' + g, q + '0f92', 0, 'vex_128' + ww, on); add('kmov' + t, 'rm', g + ',k', q + '0f93', 0, 'vex_128' + ww, on)
    for n, o in (('kshiftl', 0x32), ('kshiftr', 0x30)):
        add(n + t, 'rmi', 'k,k,imm8', '660f3a%02x' % (o + (i > 1)), 0, 'vex_128' + ('_w1' if t in 'wq' else '_w0'))
add('kunpckbw', 'rvm', 'k,k,k', '660f4b', 0, 'vex_256_w0'); add('kunpckwd', 'rvm', 'k,k,k', '0f4b', 0, 'vex_256_w0'); add('kunpckdq', 'rvm', 'k,k,k', '0f4b', 0, 'vex_256_w1')
# AVX2: many addresses; the mask is the last operand
for n, o in (('vpgather', 0x90), ('vgather', 0x92)):
    for t, w, s in (('d' if o == 0x90 else 'ps', '_w0', '32'), ('q' if o == 0x90 else 'pd', '_w1', '64')):
        add(n + 'd' + t, 'rmv', f'xmm,vx{s},xmm', '660f38%02x' % o, 0, 'vex_128' + w); add(n + 'd' + t, 'rmv', f'ymm,v{"y" if s == "32" else "x"}{s},ymm', '660f38%02x' % o, 0, 'vex_256' + w)
        r = 'xmm' if s == '32' else 'ymm'
        add(n + 'q' + t, 'rmv', f'xmm,vx{s},xmm', '660f38%02x' % (o + 1), 0, 'vex_128' + w); add(n + 'q' + t, 'rmv', f'{r},vy{s},{r}', '660f38%02x' % (o + 1), 0, 'vex_256' + w)
def both(n, en, ops, opc, w):
    """for xmm and for ymm"""
    add(n, en, ops, opc, 0, 'vex_128' + w); add(n, en, ops.replace('xmm', 'ymm').replace('128', '256'), opc, 0, 'vex_256' + w)
RVM = 'xmm,xmm,xmm_m128'
both('vhsubpd', 'rvm', RVM, '660f7d', '_wig'); both('vhsubps', 'rvm', RVM, 'f20f7d', '_wig')
add('hsubpd', 'rm', 'xmm,xmm_m128', '660f7d'); add('hsubps', 'rm', 'xmm,xmm_m128', 'f20f7d')
add('movntsd', 'mr', 'm64,xmm', 'f20f2b'); add('movntss', 'mr', 'm32,xmm', 'f30f2b')
add('extrq', 'mii', 'xmm,imm8,imm8', '660f78'); add('extrq', 'rm', 'xmm,xmm', '660f79'); add('insertq', 'rmii', 'xmm,xmm,imm8,imm8', 'f20f78'); add('insertq', 'rm', 'xmm,xmm', 'f20f79')
# AVX-VNNI-INT8 and INT16, AVX-IFMA, AVX-NE-CONVERT, SHA512, SM3, SM4
for n, p, o in (('bssd', 'f2', 0x50), ('bsud', 'f3', 0x50), ('buud', '', 0x50), ('wsud', 'f3', 0xd2), ('wusd', '66', 0xd2), ('wuud', '', 0xd2)):
    both('vpdp' + n, 'rvm', RVM, p + '0f38%02x' % o, '_w0'); both('vpdp' + n + 's', 'rvm', RVM, p + '0f38%02x' % (o + 1), '_w0')
both('vpmadd52luq', 'rvm', RVM, '660f38b4', '_w1'); both('vpmadd52huq', 'rvm', RVM, '660f38b5', '_w1')
add('vcvtneps2bf16', 'rm', 'xmm,xmm_m128', 'f30f3872', 0, 'vex_128_w0'); add('vcvtneps2bf16', 'rm', 'xmm,ymm_m256', 'f30f3872', 0, 'vex_256_w0')
for n, p, o, s in (('vbcstnebf162ps', 'f3', 'b1', 'm16'), ('vbcstnesh2ps', '66', 'b1', 'm16'), ('vcvtneebf162ps', 'f3', 'b0', 'm128'), ('vcvtneeph2ps', '66', 'b0', 'm128'), ('vcvtneobf162ps', 'f2', 'b0', 'm128'), ('vcvtneoph2ps', '', 'b0', 'm128')):
    both(n, 'rm', 'xmm,' + s, p + '0f38' + o, '_w0')
add('vsha512msg1', 'rm', 'ymm,xmm', 'f20f38cc', 0, 'vex_256_w0'); add('vsha512msg2', 'rm', 'ymm,ymm', 'f20f38cd', 0, 'vex_256_w0'); add('vsha512rnds2', 'rvm', 'ymm,ymm,xmm', 'f20f38cb', 0, 'vex_256_w0')
add('vsm3msg1', 'rvm', RVM, '0f38da', 0, 'vex_128_w0'); add('vsm3msg2', 'rvm', RVM, '660f38da', 0, 'vex_128_w0'); add('vsm3rnds2', 'rvmi', RVM + ',imm8', '660f3ade', 0, 'vex_128_w0')
both('vsm4key4', 'rvm', RVM, 'f30f38da', '_w0'); both('vsm4rnds4', 'rvm', RVM, 'f20f38da', '_w0')
for i, ccs in enumerate(('o', 'no', 'b', 'nb ae', 'z e', 'nz ne', 'be', 'nbe a', 's', 'ns', 'p', 'np', 'l', 'nl ge', 'le', 'nle g')):
    for cc in ccs.split():
        add('cmp' + cc + 'xadd', 'mrv', 'm32,r32,r32', '660f38e%x' % i, 0, 'vex_128_w0', '64'); add('cmp' + cc + 'xadd', 'mrv', 'm64,r64,r64', '660f38e%x' % i, 0, 'vex_128_w1', '64')
# AMX
def tile(n, en, ops, opc, ext=0):
    add(n, en, ops, opc, ext, 'vex_128_w0', '64')
tile('ldtilecfg', 'm', 'm', '0f3849'); tile('sttilecfg', 'm', 'm', '660f3849'); tile('tilerelease', 'z', '', '0f3849c0'); tile('tilezero', 'r', 'tmm', 'f20f3849')
tile('tileloadd', 'rm', 'tmm,msib', 'f20f384b'); tile('tileloaddt1', 'rm', 'tmm,msib', '660f384b'); tile('tilestored', 'mr', 'msib,tmm', 'f30f384b')
tile('tileloaddrs', 'rm', 'tmm,msib', 'f20f384a'); tile('tileloaddrst1', 'rm', 'tmm,msib', '660f384a')
for n, o in (('tdpbssd', 'f20f385e'), ('tdpbsud', 'f30f385e'), ('tdpbusd', '660f385e'), ('tdpbuud', '0f385e'), ('tdpbf16ps', 'f30f385c'), ('tdpfp16ps', 'f20f385c'), ('tcmmimfp16ps', '660f386c'), ('tcmmrlfp16ps', '0f386c'), ('tmmultf32ps', '660f3848')):
    tile(n, 'rmv', 'tmm,tmm,tmm', o)
# AMD: FMA4, XOP, TBM, LWP, 3DNow!
for n, o in (('vfmaddsub', 0x5c), ('vfmsubadd', 0x5e), ('vfmadd', 0x68), ('vfmsub', 0x6c), ('vfnmadd', 0x78), ('vfnmsub', 0x7c)):
    for i, t in enumerate(('ps', 'pd', 'ss', 'sd')):
        if i < 2:
            both(n + t, 'rvrm', 'xmm,xmm,xmm,xmm_m128', '660f3a%02x' % (o + i), '_w1'); both(n + t, 'rvmr', 'xmm,xmm,xmm_m128,xmm', '660f3a%02x' % (o + i), '_w0')
        elif o >= 0x68:
            s = 'xmm_m32' if i == 2 else 'xmm_m64'
            add(n + t, 'rvrm', 'xmm,xmm,xmm,' + s, '660f3a%02x' % (o + i), 0, 'vex_lig_w1'); add(n + t, 'rvmr', 'xmm,xmm,' + s + ',xmm', '660f3a%02x' % (o + i), 0, 'vex_lig_w0')
def xop(n, en, ops, opc, w=0, ext=0, y=False):
    add(n, en, ops, opc, ext, 'xop_128_w%d' % w)
    if y: add(n, en, ops.replace('xmm', 'ymm').replace('128', '256'), opc, ext, 'xop_256_w%d' % w)
for n, o, s in (('ps', '80', 'm128'), ('pd', '81', 'm128'), ('ss', '82', 'm32'), ('sd', '83', 'm64')): xop('vfrcz' + n, 'rm', 'xmm,xmm_' + s, '09' + o, y=s == 'm128')
xop('vpcmov', 'rvmr', 'xmm,xmm,xmm_m128,xmm', '08a2', 0, y=True); xop('vpcmov', 'rvrm', 'xmm,xmm,xmm,xmm_m128', '08a2', 1, y=True)
xop('vpperm', 'rvmr', 'xmm,xmm,xmm_m128,xmm', '08a3', 0); xop('vpperm', 'rvrm', 'xmm,xmm,xmm,xmm_m128', '08a3', 1)
for i, t in enumerate('bwdq'):
    xop('vpcom' + t, 'rvmi', RVM + ',imm8', '08%02x' % (0xcc + i)); xop('vpcomu' + t, 'rvmi', RVM + ',imm8', '08%02x' % (0xec + i))
    xop('vprot' + t, 'rmi', 'xmm,xmm_m128,imm8', '08%02x' % (0xc0 + i))
    for n, o in (('vprot', 0x90), ('vpshl', 0x94), ('vpsha', 0x98)):
        xop(n + t, 'rmv', 'xmm,xmm_m128,xmm', '09%02x' % (o + i)); xop(n + t, 'rvm', RVM, '09%02x' % (o + i), 1)
for n, o in (('ssww', 0x85), ('sswd', 0x86), ('ssdql', 0x87), ('ssdd', 0x8e), ('ssdqh', 0x8f), ('sww', 0x95), ('swd', 0x96), ('sdql', 0x97), ('sdd', 0x9e), ('sdqh', 0x9f)): xop('vpmac' + n, 'rvmr', 'xmm,xmm,xmm_m128,xmm', '08%02x' % o)
xop('vpmadcsswd', 'rvmr', 'xmm,xmm,xmm_m128,xmm', '08a6'); xop('vpmadcswd', 'rvmr', 'xmm,xmm,xmm_m128,xmm', '08b6')
for n, o in (('addbw', 'c1'), ('addbd', 'c2'), ('addbq', 'c3'), ('addwd', 'c6'), ('addwq', 'c7'), ('adddq', 'cb'), ('addubw', 'd1'), ('addubd', 'd2'), ('addubq', 'd3'), ('adduwd', 'd6'), ('adduwq', 'd7'), ('addudq', 'db'), ('subbw', 'e1'), ('subwd', 'e2'), ('subdq', 'e3')): xop('vph' + n, 'rm', 'xmm,xmm_m128', '09' + o)
for s, w, on in (('32', 0, ''), ('64', 1, '64')):
    def g(n, en, ops, opc, ext=0): add(n, en, ops, opc, ext, 'xop_128_w%d' % w, on)
    for n, o, e in (('blcfill', '01', 1), ('blsfill', '01', 2), ('blcs', '01', 3), ('tzmsk', '01', 4), ('blcic', '01', 5), ('blsic', '01', 6), ('t1mskc', '01', 7), ('blcmsk', '02', 1), ('blci', '02', 6)): g(n, 'vm', f'r{s},rm{s}', '09' + o, e)
    g('bextr', 'rmi', f'r{s},rm{s},imm32', '0a10'); g('llwpcb', 'm', 'r' + s, '0912', 0); g('slwpcb', 'm', 'r' + s, '0912', 1); g('lwpins', 'vmi', f'r{s},rm32,imm32', '0a12', 0); g('lwpval', 'vmi', f'r{s},rm32,imm32', '0a12', 1)
for n, o in dict(pi2fw=0x0c, pi2fd=0x0d, pf2iw=0x1c, pf2id=0x1d, pfnacc=0x8a, pfpnacc=0x8e, pfcmpge=0x90, pfmin=0x94, pfrcp=0x96, pfrsqrt=0x97, pfsub=0x9a, pfadd=0x9e, pfcmpgt=0xa0, pfmax=0xa4, pfrcpit1=0xa6, pfrsqit1=0xa7, pfsubr=0xaa, pfacc=0xae, pfcmpeq=0xb0, pfmul=0xb4, pfrcpit2=0xb6, pmulhrw=0xb7, pswapd=0xbb, pavgusb=0xbf).items():
    add(n, 'rm', 'mm,mm_m64', '0f0f', o, 'now')
add('rmpquery', 'z', '', 'f30f01fd', 0, 'none', '64')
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
/// A second r is in the upper half of a last byte.
pub const En = enum(u8) { '''+', '.join(ens)+''' };
pub const Kind = enum(u8) {''')
line='   '
for o in opl:
    if len(line)+len(o)>100: out.append(line); line='   '
    line+=' '+o+','
out.append(line); out.append('};')
out.append('''pub const Mode = enum(u8) { none, short, long, wait, vex_128_w0, vex_128_w1, vex_128_wig, vex_256_w0, vex_256_w1, vex_256_wig, vex_lig_w0, vex_lig_w1, vex_lig_wig, vex_lz_w0, vex_lz_w1, vex_lz_wig, xop_128_w0, xop_128_w1, xop_256_w0, xop_256_w1, now };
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
