# Files for `image_check MODEL_FOLDER OUT_FOLDER builds`: small matrices of 8 bits a weight as other programs store
# them, with their numbers worked out by numpy, and the names of all tensors of Z-Image as three programs give them,
# in files of 6 GB without numbers that take no room on the disk (NTFS).
#   python builds_ref.py OUT_FOLDER
# Layouts as in the headers of PuppetVision/sdxl_base_and_refiner_01_int8_comfyui, lightx2v/Z-Image-Turbo-Quantized,
# Kijai/Z-Image_comfy_fp8_scaled, T5B/Z-Image-Turbo-FP8 and Comfy-Org/z_image_turbo ("convrot").
import sys,os,json,struct,numpy as np
O=sys.argv[1].rstrip("/\\")+"/"; os.makedirs(O,exist_ok=True); R=np.random.default_rng(6)
SIZE={"F32":4,"BF16":2,"I8":1,"U8":1,"F8_E4M3":1,"F8_E5M2":1}
def head(t):
    """t: name -> (kind, shape); wide numbers first. Gives the header and where each begins"""
    h={}; at=0
    for n in sorted(t,key=lambda n:(-SIZE[t[n][0]],n)):
        k,s=t[n]; size=SIZE[k]*int(np.prod(s,dtype=np.int64)); h[n]={"dtype":k,"shape":list(s),"data_offsets":[at,at+size]}; at+=size
    b=json.dumps(h,separators=(",",":")).encode(); b+=b" "*(-len(b)%8); return struct.pack("<Q",len(b))+b,h,at
def put(n,x): np.asarray(x,dtype="<f4").tofile(O+n+".f32")

# E4M3 by its definition: every pattern's number, and the nearest of them
def number(b):
    e,m=b>>3&15,b&7; x=m/8*2.**-6 if e==0 else (1+m/8)*2.**(e-7); return -x if b&128 else x
ALL=np.array([number(b) for b in range(256)],dtype="<f4"); GOOD=[b for b in range(256) if b&127!=127]
def pack8(x): g=ALL[GOOD]; return np.array(GOOD,dtype="u1")[np.abs(x[...,None]-g).argmin(-1)]
def packed(x):
    s=np.abs(x).max(1,keepdims=True).astype("<f4")/np.float32(127); return np.clip(np.round(x/s),-127,127).astype("i1"),s

H,W=96,64; T={}; D={}
def add(n,k,x): T[n]=(k,x.shape); D[n]=x.tobytes()
def note(stem,text): add(stem+".comfy_quant","U8",np.frombuffer(text.encode(),dtype="u1"))
def made(): return (R.standard_normal((H,W))*R.uniform(.02,3,(H,1))).astype("<f4")
def done(stem,x): put("builds_"+stem,x); put(f"builds_{stem}_sums",x.astype("f8").sum(1))
plain='{"format": "int8_tensorwise"}'
q,s=packed(made()); add("rows.weight","I8",q); add("rows.weight_scale","F32",s); note("rows",plain); done("rows",q*s)
x=made(); s=np.array([np.abs(x).max()/448],dtype="<f4"); b=pack8(x/s); add("one.weight","F8_E4M3",b); add("one.scale_weight","F32",s); done("one",ALL[b]*s)
b=pack8(made()); add("none.weight","F8_E4M3",b); done("none",ALL[b])
x=made(); s=np.array(np.abs(x).max()/448,dtype="<f4"); b=pack8(x/s); add("scalar.weight","F8_E4M3",b); add("scalar.weight_scale","F32",s); note("scalar",'{"format": "float8_e4m3fn"}'); done("scalar",ALL[b]*s)
three=[]
for n in "qkv": q,s=packed(made()); add(n+".weight","I8",q); add(n+".weight_scale","F32",s); three.append(q*s)
three=np.concatenate(three); put("builds_split",three)
up,down=((R.standard_normal(z)*.3).astype("<f4") for z in((200,16),(W,16)))
# in numbers that bf16 holds, so that the card reads the same
up,down=((np.frombuffer(x.tobytes(),"<u4")&0xffff0000).view("<f4").reshape(x.shape) for x in(up,down))
put("builds_change",np.concatenate([up.ravel(),down.ravel()])); more=three.copy(); more[40:240]+=up@down.T; put("builds_split_changed",more)
# those that must be refused
q,s=packed(made()); add("turned.weight","I8",q); add("turned.weight_scale","F32",s); note("turned",'{"format": "int8_tensorwise", "convrot": true, "convrot_groupsize": 256}')
add("e5.weight","F8_E5M2",pack8(made())); add("bare.weight","I8",q)
h,where,_=head(T)
with open(O+"builds_small.safetensors","wb") as f:
    f.write(h)
    for n in where: f.write(D[n])

def zimage(way):
    t={}; w,inner=3840,10240; other=way=="diffusers"; pre="model.diffusion_model." if way=="before" else ""
    small="I8" if other else "F8_E4M3"; rest={"diffusers":"BF16","own":"F32","before":"F8_E4M3"}[way]
    def matrix(n,o,i,k=small):
        t[pre+n+".weight"]=(k,(o,i))
        if k=="I8": t[pre+n+".weight_scale"]=("F32",(o,1))
        elif way=="own": t[pre+n+".scale_weight"]=("F32",(1,))
    def row(n,*s): t[pre+n]=(rest,s)
    for kind,count in(("noise_refiner",2),("context_refiner",2),("layers",30)):
        for i in range(count):
            b=f"{kind}.{i}."
            if other:
                for p in("to_q","to_k","to_v","to_out.0"): matrix(b+"attention."+p,w,w)
                row(b+"attention.norm_q.weight",128); row(b+"attention.norm_k.weight",128)
            else:
                matrix(b+"attention.qkv",3*w,w); matrix(b+"attention.out",w,w); row(b+"attention.q_norm.weight",128); row(b+"attention.k_norm.weight",128)
            matrix(b+"feed_forward.w1",inner,w); matrix(b+"feed_forward.w2",w,inner); matrix(b+"feed_forward.w3",inner,w)
            for n in("attention_norm1","attention_norm2","ffn_norm1","ffn_norm2"): row(b+n+".weight",w)
            if kind!="context_refiner": matrix(b+"adaLN_modulation.0",4*w,256); row(b+"adaLN_modulation.0.bias",4*w)
    into,last=("all_x_embedder.2-1","all_final_layer.2-1.") if other else ("x_embedder","final_layer.")
    k=rest if other else small                        # diffusers' file has these in 16 bits
    matrix(into,w,64,k); row(into+".bias",w); matrix(last+"linear",64,w); row(last+"linear.bias",64); matrix(last+"adaLN_modulation.1",w,256); row(last+"adaLN_modulation.1.bias",w)
    row("cap_embedder.0.weight",2560); matrix("cap_embedder.1",w,2560,k); row("cap_embedder.1.bias",w); row("x_pad_token",1,w); row("cap_pad_token",1,w)
    matrix("t_embedder.mlp.0",1024,256,k); row("t_embedder.mlp.0.bias",1024); matrix("t_embedder.mlp.2",256,1024,k); row("t_embedder.mlp.2.bias",256)
    return t
def hollow(path,h,size):
    import ctypes,msvcrt
    with open(path,"wb") as f:
        n=ctypes.c_ulong(); go=ctypes.windll.kernel32.DeviceIoControl      # FSCTL_SET_SPARSE
        if not go(ctypes.c_void_p(msvcrt.get_osfhandle(f.fileno())),0x900c4,None,0,None,0,ctypes.byref(n),None): raise SystemExit("this disk has no files with holes")
        f.write(h); f.truncate(len(h)+size)
for way in("diffusers","own","before"):
    h,where,size=head(zimage(way)); hollow(O+f"builds_names_{way}.safetensors",h,size); print(way,len(where),"tensors,",len(h)+size,"bytes with the holes")
