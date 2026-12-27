# Numbers of the reference (diffusers) for video_check, Wan 2.1 VACE. Run it in scratchpad/image:
#   python vace/vaceref.py small                    small random models -> vace/small, numbers -> vace/ref
#   python vace/vaceref.py real vae|dit|clip|all    the real weights -> vace/rref (about 10 GB of main memory for dit and clip)
import sys,json,os,struct,numpy as np,torch
from diffusers import AutoencoderKLWan,WanVACETransformer3DModel,WanVACEPipeline,UniPCMultistepScheduler
from PIL import Image
torch.manual_seed(5); torch.set_num_threads(8); torch.set_grad_enabled(False)
REAL=sys.argv[1]=="real"; WHAT=sys.argv[2] if len(sys.argv)>2 else "all"
M="C:/Just-Things/Projects/Models/wan2.1-vace-1.3b/" if REAL else "vace/small/"
O="vace/rref/" if REAL else "vace/ref/"
for p in (M,O): os.makedirs(p,exist_ok=True)
def want(x): return WHAT in("all",x)
def out(n,x): np.asarray(x.detach().contiguous().float().numpy(),dtype=np.float32).tofile(O+n+".f32")
def last(x): return x[0].permute(1,2,3,0)   # c t h w -> t h w c
# How far the original in 16 bits is from itself in 32: its products read bf16, as under
# autocast in Wan's own code; what comes of the time stays in f32, as there. One number.
def yard(n,x,y):
    e=((y.float()-x.float()).norm()/x.float().norm()).item(); print(n,"in 16 bits is off by",e); assert 0<e<1; np.array([e],dtype=np.float32).tofile(O+n+"_yard.f32")
class short:
    def __init__(s,w): s.w=w; s.old=w.forward; s.exact=[w.condition_embedder.time_embedder,w.condition_embedder.time_proj]
    def __enter__(s):
        def full(f):
            def run(*a,**k):
                with torch.autocast("cpu",enabled=False): return f(*[x.float() if torch.is_tensor(x) else x for x in a],**k)
            return run
        def run(*a,**k):
            with torch.autocast("cpu",dtype=torch.bfloat16): r=s.old(*a,**k)
            return tuple(x.float() for x in r) if isinstance(r,tuple) else type(r)(sample=r.sample.float())
        for m in s.exact: m.forward=full(m.forward)
        s.w.forward=run
    def __exit__(s,*_):
        for m in s.exact+[s.w]: del m.forward   # what was set on the object hides the class's own
def write_gguf(path,ts):
    s=lambda b: struct.pack("<Q",len(b))+b
    h=b"GGUF"+struct.pack("<IQQ",3,len(ts),1)+s(b"general.architecture")+struct.pack("<I",8)+s(b"wan"); at=0; body=b""
    for n,x in ts.items():
        x=x.detach().float().numpy(); h+=s(n.encode())+struct.pack("<I",x.ndim)+b"".join(struct.pack("<Q",d) for d in x.shape[::-1])+struct.pack("<IQ",0,at)
        b=x.tobytes(); b+=bytes(-len(b)%32); body+=b; at+=len(b)
    h+=bytes(-len(h)%32); open(path,"wb").write(h+body)
def write_st(path,ts):
    head={};at=0;body=b""
    for n,x in ts.items():
        a=x.detach().numpy().astype(np.float16); b=a.tobytes(); head[n]={"dtype":"F16","shape":list(a.shape),"data_offsets":[at,at+len(b)]}; at+=len(b); body+=b
    j=json.dumps(head).encode(); j+=b" "*(-len(j)%8); open(path,"wb").write(struct.pack("<Q",len(j))+j+body)

# ---- the picture coder; Wan's own names
def vn(k):
    a=k.split("."); e,r=a[0],a[1:]
    if e=="quant_conv": return "conv1."+r[0]
    if e=="post_quant_conv": return "conv2."+r[0]
    res={"norm1":"residual.0","conv1":"residual.2","norm2":"residual.3","conv2":"residual.6","conv_shortcut":"shortcut"}
    if r[0]=="conv_in": return f"{e}.conv1.{r[1]}"
    if r[0]=="norm_out": return f"{e}.head.0.{r[1]}"
    if r[0]=="conv_out": return f"{e}.head.2.{r[1]}"
    if r[0]=="mid_block":
        if r[1]=="attentions": return f"{e}.middle.1."+".".join(r[3:])
        return f"{e}.middle.{2*int(r[2])}.{res[r[3]]}.{r[4]}"
    if r[0]=="down_blocks": return f"{e}.downsamples.{r[1]}."+(f"{res[r[2]]}.{r[3]}" if r[2] in res else ".".join(r[2:]))
    i=4*int(r[1])
    return f"{e}.upsamples.{i+int(r[3])}.{res[r[4]]}.{r[5]}" if r[2]=="resnets" else f"{e}.upsamples.{i+3}."+".".join(r[4:])
def coder():
    if REAL:
        from safetensors.torch import load_file
        c=json.load(open(M+"vae.json")); f=load_file(M+"vae.safetensors")
        v=AutoencoderKLWan(**{k:x for k,x in c.items() if k[0]!="_"}).eval()
        v.load_state_dict({k:f.pop(vn(k)).float() for k in v.state_dict()},strict=True); assert not f,list(f)
    else:
        c={"latents_mean":(torch.randn(16)*.3).tolist(),"latents_std":(torch.rand(16)*.5+.4).tolist()}
        v=AutoencoderKLWan(base_dim=32,z_dim=16,dim_mult=[1,2,4,4],num_res_blocks=2,attn_scales=[],temperal_downsample=[False,True,True],**c).eval()
        for k,p in v.named_parameters():
            if "gamma" in k: p.copy_(torch.rand_like(p)+.5)
            p.copy_(p.half().float())
        write_st(M+"vae.safetensors",{vn(k):x for k,x in v.state_dict().items()}); json.dump({**c,"z_dim":16},open(M+"vae.json","w"))
    return v,torch.tensor(c["latents_mean"]).view(1,-1,1,1,1),torch.tensor(c["latents_std"]).view(1,-1,1,1,1)
def smooth(n,t,h,w): return torch.nn.functional.interpolate(torch.randn(1,3,n,h//16+1,w//16+1),size=(t,h,w),mode="trilinear").clamp(-1,1)

# ---- the network
R=[("condition_embedder.time_embedder.linear_1","time_embedding.0"),("condition_embedder.time_embedder.linear_2","time_embedding.2"),("condition_embedder.time_proj","time_projection.1"),("condition_embedder.text_embedder.linear_1","text_embedding.0"),("condition_embedder.text_embedder.linear_2","text_embedding.2"),(".to_out.0",".o"),(".to_","."),("attn1","self_attn"),("attn2","cross_attn"),("ffn.net.0.proj","ffn.0"),("ffn.net.2","ffn.2"),(".norm2.",".norm3.")]
def tn(k):
    if k=="scale_shift_table": return "head.modulation"
    k=k.replace("scale_shift_table","modulation")
    k=k.replace("proj_in","before_proj").replace("proj_out","after_proj") if k.startswith("vace_blocks") else k.replace("proj_out","head.head")
    for a,b in R: k=k.replace(a,b)
    return k
def network():
    if REAL:
        import gguf
        c=dict(num_attention_heads=12,attention_head_dim=128,in_channels=16,out_channels=16,text_dim=4096,freq_dim=256,ffn_dim=8960,num_layers=30,cross_attn_norm=True,vace_layers=list(range(0,30,2)),vace_in_channels=96)
        T={t.name:t for t in gguf.GGUFReader(M+"transformer.gguf").tensors}
        def g(n):
            t=T.pop(n); x=t.data
            if t.tensor_type==gguf.GGMLQuantizationType.BF16: y=(np.frombuffer(x.tobytes(),"<u2").astype("<u4")<<16).view("<f4")
            else: y=gguf.quants.dequantize(x,t.tensor_type)
            return torch.from_numpy(np.array(y,dtype=np.float32).reshape([int(d) for d in t.shape][::-1]))
        with torch.device("meta"): w=WanVACETransformer3DModel(**c).eval()
        w.load_state_dict({k:g(tn(k)).reshape(p.shape) for k,p in w.state_dict().items()},strict=True,assign=True); assert not T,list(T)
        # (made on "meta": what is no weight is worked out again)
        w.rope=type(w.rope)(128,(1,2,2),1024); w.condition_embedder.timesteps_proj=type(w.condition_embedder.timesteps_proj)(num_channels=256,flip_sin_to_cos=True,downscale_freq_shift=0)
        return w
    w=WanVACETransformer3DModel(num_attention_heads=2,attention_head_dim=128,in_channels=16,out_channels=16,text_dim=64,freq_dim=256,ffn_dim=512,num_layers=4,cross_attn_norm=True,vace_layers=[0,2],vace_in_channels=96).eval()
    for k,p in w.named_parameters(): p.copy_(torch.randn_like(p)*(.06 if p.ndim>=2 and "table" not in k else .1)+(1 if k.endswith(("norm_q.weight","norm_k.weight","norm2.weight")) else 0))
    write_gguf(M+"transformer.gguf",{tn(k):x for k,x in w.state_dict().items()})
    import shutil
    for f in ("text_encoder.gguf","spiece.model"): shutil.copyfile("vid/small/"+f,M+f)
    return w

if want("vae") or want("clip"): V,A,D=coder()
if want("dit") or want("clip"): W=network()
if want("vae"):
    p=smooth(5,13,64,96); out("enc_in",last(p)); z=(V.encode(p).latent_dist.mode()-A)/D; out("enc_out",last(z)); print("latents",tuple(z.shape),z.mean(),z.std())
    if not REAL: z=torch.randn_like(z)
    out("dec_in",last(z)); d=V.decode(z*D+A).sample; out("dec_out",last(d)); print("back",tuple(d.shape),d.std(),(d-p).abs().mean())
if want("dit") or want("clip"):
    wide=4096 if REAL else 64; T=[]
    for i,name in enumerate(("vace_text","vace_less")):
        # What UMT5 said once, if vtext.py left it; otherwise anything of about that size.
        f="vid/rref/text_out.f32"; n=200-90*i
        t=torch.from_numpy(np.fromfile(f,dtype=np.float32).reshape(-1,wide)[-n:].copy()) if REAL and os.path.exists(f) else torch.randn(n,wide)*(.05 if REAL else .6)
        out(name,t); T.append(torch.nn.functional.pad(t,(0,0,0,512-n))[None])
if want("dit"):
    x=torch.randn(1,16,4,8,12); g=torch.randn(1,32,4,8,12); out("vace_in",last(x)); out("vace_guide",last(g))
    m=torch.ones(1,64,4,8,12); m[:,:,:1]=0
    for name,k in(("vace_out",1.),("vace_soft",.4)):
        go=lambda: W(hidden_states=x,timestep=torch.tensor([757.]),encoder_hidden_states=T[0],control_hidden_states=torch.cat((g,m),1),control_hidden_states_scale=torch.full((len(W.config.vace_layers),),k)).sample
        y=go(); out(name,last(y)); print(name,y.std())
        if REAL:
            with short(W): yard(name,y,go())
if want("clip"):
    b=((smooth(5,13,128,128)[0]+1)*127.5).round().clamp(0,255).permute(1,2,3,0); l=((smooth(2,2,128,128)[0]+1)*127.5).round().clamp(0,255).permute(1,2,3,0)
    out("clip_film",b); out("clip_looks",l); pil=lambda x:[Image.fromarray(i.numpy().astype(np.uint8)) for i in x]
    # diffusers puts each picture in front of the last one, Wan's own code keeps their order: so the other way round here.
    film,looks=pil(b),pil(l)[::-1]
    P=WanVACEPipeline(tokenizer=None,text_encoder=None,vae=V,transformer=W,scheduler=UniPCMultistepScheduler(prediction_type="flow_prediction",use_flow_sigmas=True,flow_shift=16.,num_train_timesteps=1000))
    v,m,r=P.preprocess_conditions(film,None,looks,1,128,128,13,torch.float32,"cpu"); g=P.prepare_video_latents(v,m,r,None,"cpu"); out("clip_guide",last(g)); k=P.prepare_masks(m,r,None); assert k.shape==(1,64,6,16,16) and k[:,:,:2].max()==0 and k[:,:,2:].min()==1
    x=torch.randn(1,16,6,16,16); out("clip_noise",last(x))
    go=lambda: P(video=film,reference_images=looks,prompt_embeds=T[0],negative_prompt_embeds=T[1],height=128,width=128,num_frames=13,num_inference_steps=3,guidance_scale=4.,latents=x.clone(),output_type="latent").frames
    y=go(); out("clip_out",last(y)); print("clip",tuple(y.shape),y.std())
    if REAL:
        with short(W): yard("clip_out",y,go())
