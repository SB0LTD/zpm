# Numbers of the reference (diffusers, transformers) for sdxl_check:
#   python sdxlref.py MODEL_FOLDER OUT_FOLDER [walk text unet lora vae run edges]
# MODEL_FOLDER as on the hub: the one file of all parts, the folders with the settings, the example LoRA and
# embeddings/prtkl.safetensors. edges also takes ../sdxl-canny-adapter (TencentARC/t2i-adapter-canny-sdxl-1.0). walk needs no model. The others keep about 9 GB in main memory; everything is worked
# out in f32 on the processor, in about 5 minutes.
import sys,os,json,math,numpy as np,torch
torch.set_grad_enabled(False); torch.set_num_threads(8); torch.manual_seed(5)
M,O=sys.argv[1].rstrip("/\\")+"/",sys.argv[2].rstrip("/\\")+"/"; os.makedirs(O,exist_ok=True)
W=sys.argv[3:] or ["walk","text","unet","lora","vae","run","edges"]
FILE=M+"sd_xl_base_1.0_0.9vae.safetensors"
def put(n,x): np.asarray(x.detach().contiguous().double().numpy() if torch.is_tensor(x) else x,dtype="<f4").tofile(O+n+".f32")
def last(x): return x[0].permute(1,2,0)   # c h w -> h w c

# ---- the engine's own noise, so that both start from the same
B=(1<<64)-1
def mix(x):
    z=(x+0x9e3779b97f4a7c15)&B; z=((z^(z>>30))*0xbf58476d1ce4e5b9)&B; z=((z^(z>>27))*0x94d049bb133111eb)&B; return z^(z>>31)
def noise(seed,n):
    st=mix(seed&B); o=[]
    for i in range(0,n,2):
        a,b=mix((st+i)&B),mix((st+i+1)&B); r=math.sqrt(-2*math.log(((a>>11)+1)*2.0**-53)); w=(b>>11)*2.0**-53*2*math.pi; o+=[r*math.cos(w),r*math.sin(w)]
    return torch.tensor(np.asarray(o,dtype="<f4"),dtype=torch.float64)
def latent(seed,h,w): return noise(seed,h*w*4).view(h,w,4).permute(2,0,1)[None]

from diffusers import EulerDiscreteScheduler as E,EulerAncestralDiscreteScheduler as A,DPMSolverMultistepScheduler as D,UniPCMultistepScheduler as U
import diffusers.schedulers.scheduling_euler_ancestral_discrete as ancestral
C=json.load(open(M+"scheduler/scheduler_config.json"))
def karras(n,**k):
    s=D.from_config(C,**k); s.set_timesteps(n); return s.sigmas.double()
def walk():
    for n in(8,30):
        s=E.from_config(C); s.set_timesteps(n); put(f"levels_even_{n}",s.sigmas); put(f"times_even_{n}",s.timesteps)
        put(f"levels_karras_{n}",karras(n,use_karras_sigmas=True)); put(f"levels_exponential_{n}",karras(n,use_exponential_sigmas=True))
    L=[x/(1+x) for x in(14.6146,7.1,3.2,1.5,.7,.3,.1,0)]; put("walk_levels",L); L=[float(x) for x in np.asarray(L,dtype="<f4")]
    S=[l/(1-l) for l in L]; N=1024
    for name,make in(("euler",lambda:E.from_config(C)),("euler_a",lambda:A.from_config(C)),("dpm_2m",lambda:D.from_config(C,algorithm_type="dpmsolver++")),("dpm_2m_sde",lambda:D.from_config(C,algorithm_type="sde-dpmsolver++")),("unipc",lambda:U.from_config(C,solver_type="bh2"))):
        s=make(); s.set_timesteps(len(S)-1); s.sigmas=torch.tensor(S,dtype=torch.float64); s.timesteps=torch.arange(len(S)-1,0,-1.); s._step_index=0
        x=noise(3,N)[None]*1.; out=[]                  # as the engine counts: (picture + sigma noise) / (1 + sigma)
        for i in range(len(S)-1):
            sg,to=S[i],S[i+1]; fresh=noise(7+(i+1)*0x9e3779b97f4a7c15,N)[None]; ancestral.randn_tensor=lambda *a,**k: fresh
            picture=torch.sin(3*x+L[i]); X=x*(1+sg); eps=(X-picture)/sg; own=name.startswith("euler"); f=1 if own else 1/math.sqrt(1+sg*sg); g=1 if own else 1/math.sqrt(1+to*to)
            if own: s.is_scale_input_called=True
            k={"variance_noise":fresh} if name=="dpm_2m_sde" else {}
            x=s.step(eps,s.timesteps[i],X*f,return_dict=False,**k)[0].double()/g/(1+to); out.append(x.numpy().ravel())
        put("walk_"+name,np.concatenate(out))
if "walk" in W: walk(); print("walk")
if set(W)<={"walk"}: sys.exit()

from safetensors.torch import load_file,save_file
from diffusers import StableDiffusionXLPipeline,UNet2DConditionModel
from diffusers.loaders.single_file_utils import convert_ldm_unet_checkpoint
from diffusers.pipelines.stable_diffusion_xl.pipeline_stable_diffusion_xl import rescale_noise_cfg
P=StableDiffusionXLPipeline.from_single_file(FILE,config=M,torch_dtype=torch.float16,local_files_only=True); P.vae.float(); P.text_encoder.float(); P.text_encoder_2.float()
# The network keeps the 16 bits of the file; each layer is widened to 32 while it works, so nothing is rounded.
EXTRA={}                                              # what a LoRA adds, by the name of the weight
def widened(m,name):
    def go(x):
        w=m.weight.float(); b=None if m.bias is None else m.bias.float()
        if name in EXTRA: s,up,down=EXTRA[name]; w=w+s*(up.flatten(1)@down.flatten(1)).view(w.shape)
        return torch.nn.functional.linear(x,w,b) if isinstance(m,torch.nn.Linear) else torch.nn.functional.conv2d(x,w,b,m.stride,m.padding,m.dilation,m.groups)
    m.forward=go
for n,m in P.unet.named_modules():
    if isinstance(m,(torch.nn.Linear,torch.nn.Conv2d)): widened(m,n+".weight")
    elif next(m.parameters(recurse=False),None) is not None: m.float()

# ---- text. Texts as sdxl_check has them.
TEXTS=["A watercolor of a lighthouse on a cliff at dawn, gulls in the wind"]
LONG="An old harbour town in autumn, "+"red brick houses with slate roofs, wooden boats, ropes and barrels on the quay, "*6+"painted in oil"
def ids(t,words): return t(words,add_special_tokens=False).input_ids
def encode(rows,skip=2):
    """rows: token ids for each of the two encoders, without beginning and end, 75 at most"""
    both=[]
    for ids_,te,pad in((rows[0],P.text_encoder,49407),(rows[1],P.text_encoder_2,0)):
        full=[49406,*ids_,49407]; full+=[pad]*(77-len(full)); r=te(torch.tensor([full]),output_hidden_states=True); both.append(r.hidden_states[-skip][0])
    end=len(rows[1])+1; return torch.cat(both,-1),P.text_encoder_2.text_projection(r.last_hidden_state[:,end])[0]
def plain(words,skip=2): return encode((ids(P.tokenizer,words),ids(P.tokenizer_2,words)),skip)
SAID=plain(TEXTS[0]); NOTHING=(torch.zeros(77,2048),torch.zeros(1280))
def text():
    put("text_plain",SAID[0]); put("text_plain_one",SAID[1])
    put("text_skip",plain(TEXTS[0],4)[0])
    # "a (red:1.4) kite over [grey] hills"
    words=["a","red","kite","over","grey","hills"]; t=[ids(P.tokenizer,w) for w in words]; z,one=plain(" ".join(words)); w=torch.ones(77); at=1
    for word,i in zip(words,t): w[at:at+len(i)]={"red":1.4,"grey":1/1.1}.get(word,1); at+=len(i)
    empty=plain("")[0]; put("text_weights",empty+w[:,None]*(z-empty)); put("text_weights_one",one)
    i=ids(P.tokenizer,LONG); parts=[i[k:k+75] for k in range(0,len(i),75)]; assert 1<len(parts)<=4,len(i)
    z=[encode((p,p)) for p in parts]; put("text_long",torch.cat([x[0] for x in z])); put("text_long_one",z[0][1])
    # an embedding: its rows as new tokens
    e=load_file(M+"embeddings/prtkl.safetensors"); new=[]
    for te,k in((P.text_encoder,"clip_l"),(P.text_encoder_2,"clip_g")):
        old=te.get_input_embeddings(); more=torch.nn.Embedding.from_pretrained(torch.cat([old.weight,e[k].float()])); te.set_input_embeddings(more); new.append((te,old))
    mine=[49408+k for k in range(len(e["clip_l"]))]; row=[*ids(P.tokenizer,"a photo of"),*mine,*ids(P.tokenizer,", a ceramic owl")]
    z,one=encode((row,row)); put("text_taught",z); put("text_taught_one",one)
    for te,old in new: te.set_input_embeddings(old)
if "text" in W: text(); print("text")

# ---- the picture model
def eps(unet,x,t,said,h,w,seen=None):
    """x: as the model takes it; seen: what the adapter adds"""
    more={} if seen is None else {"down_intrablock_additional_residuals":[v.clone() for v in seen]}
    return unet(x.float(),torch.tensor(float(t)),encoder_hidden_states=said[0][None],added_cond_kwargs={"text_embeds":said[1][None],"time_ids":torch.tensor([[h*8.,w*8.,0,0,h*8.,w*8.]])},return_dict=False,**more)[0].double()
if "unet" in W:
    for n,(t,h,w) in enumerate(((601.,32,40),(33.25,32,32))): put(f"unet_{n}",last(eps(P.unet,latent(11,h,w),t,SAID,h,w)))
    print("unet")

def lora():
    S=.8; f=load_file(M+"sd_xl_offset_example-lora_1.0.safetensors"); big=load_file(FILE); pre="model.diffusion_model."
    names={"lora_unet_"+k[len(pre):-7].replace(".","_"):k for k in big if k.startswith(pre) and k.endswith(".weight")}
    order=[k for k in big if k.startswith(pre)]; del big
    # which name diffusers gives to each: renamed with one number in place of each tensor
    numbered={k:torch.tensor([float(i)]) for i,k in enumerate(order)}
    theirs={order[int(v)]:k for k,v in convert_ldm_unet_checkpoint(numbered,config=dict(P.unet.config)).items()}
    second={}; done=0
    for k in [k for k in f if k.endswith(".lora_down.weight")]:
        stem=k[:-17]; down,up=f[k].float(),f[stem+".lora_up.weight"].float(); r=down.shape[0]; up=up*float(f.get(stem+".alpha",torch.tensor(float(r))))/r
        name=theirs[names[stem]]; EXTRA[name]=(S,up,down); done+=1
        second["unet."+name[:-7]+".lora_A.weight"]=down.contiguous(); second["unet."+name[:-7]+".lora_B.weight"]=up.contiguous()
    save_file(second,O+"offset_other_names.safetensors"); print("lora:",done,"matrices")
    put("lora_unet",last(eps(P.unet,latent(11,32,40),601.,SAID,32,40)))
    assert len(EXTRA)==done and all(k in dict(P.unet.named_parameters()) for k in EXTRA); EXTRA.clear()     # as it was
    # the text encoders, with made-up numbers
    small={}; back=[]
    for te,pre in((P.text_encoder,"lora_te1_"),(P.text_encoder_2,"lora_te2_")):
        for n,m in te.named_modules():
            if not isinstance(m,torch.nn.Linear) or ".layers." not in n or int(n.split(".layers.")[1].split(".")[0])%3: continue
            m_=n if n.startswith("text_model.") else "text_model."+n
            down,up=torch.randn(4,m.in_features)*.05,torch.randn(m.out_features,4)*.05; stem=pre+m_.replace(".","_")
            small|={stem+".lora_down.weight":down,stem+".lora_up.weight":up,stem+".alpha":torch.tensor(2.)}; back.append((m,m.weight.clone())); m.weight+=S*.5*up@down
    save_file(small,O+"text_lora.safetensors"); z,one=plain(TEXTS[0]); put("lora_text",z); put("lora_text_one",one)
    for m,w in back: m.weight.copy_(w)
if "lora" in W: lora()

# ---- the picture coder
def scene(h,w):
    y,x=torch.meshgrid(torch.linspace(-1,1,h),torch.linspace(-1,1,w),indexing="ij")
    p=torch.stack([.7*torch.sin(3*x+y),.6*y+.2*torch.cos(9*x),.5-.8*(x*x+y*y).clamp(max=1)]); p[:,h//3:h//2,w//4:w//2]=torch.tensor([.8,-.6,-.7])[:,None,None]; return p[None].clamp(-1,1)
F=P.vae.config.scaling_factor
def coded(p): return P.vae.encode(p.float()).latent_dist.mode()*F
if "vae" in W:
    most=[0.]
    hooks=[m.register_forward_hook(lambda m,i,o: most.__setitem__(0,max(most[0],float(o.abs().max())))) for m in P.vae.modules() if type(m).__name__=="ResnetBlock2D"]
    p=scene(256,320); put("vae_picture",last(p)); z=coded(p); put("vae_latents",last(z)); a=most[0]; most[0]=0
    put("vae_pixels",last(P.vae.decode(z/F,return_dict=False)[0])); print(f"vae: largest number between its parts {a:.0f} on the way in, {most[0]:.0f} on the way out")
    for h in hooks: h.remove()

# ---- whole pictures, 256 x 256
def time_of(s):
    kept=torch.cumprod(1-torch.linspace(C["beta_start"]**.5,C["beta_end"]**.5,1000,dtype=torch.float64)**2,0); t=((1-kept)/kept)**.5; return float(np.interp(math.log(max(s,1e-10)),np.log(t.numpy()),np.arange(1000)))
def go(name,sch,sigmas,X,guidance,rescale,seen=None,looks=0):
    out=[]; left=NOTHING
    for i in range(len(sigmas)-1):
        s,to=float(sigmas[i]),float(sigmas[i+1]); c=1/math.sqrt(1+s*s); t=time_of(s)
        here=seen if i<looks else None; e=eps(P.unet,X*c,t,SAID,32,32,here); u=eps(P.unet,X*c,t,left,32,32,here); g=u+guidance*(e-u)
        if rescale: g=rescale_noise_cfg(g,e,guidance_rescale=rescale)
        if isinstance(sch,E): sch.is_scale_input_called=True; X=sch.step(g,sch.timesteps[i],X,return_dict=False)[0].double()
        else: X=sch.step(g,sch.timesteps[i],X*c,return_dict=False)[0].double()*math.sqrt(1+to*to)
        out.append(last(X/(1+to)).numpy().ravel()); print(name,i+1)
    put("run_"+name,np.concatenate(out)); return X
def run():
    s=E.from_config(C); s.set_timesteps(4); s.sigmas=s.sigmas.double(); s._step_index=0; X=latent(21,32,32)*math.sqrt(float(s.sigmas[0])**2+1); X=go("text",s,s.sigmas,X,5.,0.)
    put("run_text_pixels",last(P.vae.decode((X/F).float(),return_dict=False)[0]))
    p=scene(256,256); put("run_source",last(p)); s=D.from_config(C,use_karras_sigmas=True); s.set_timesteps(8); s.sigmas=s.sigmas.double()[4:]; s.timesteps=torch.arange(4,0,-1.); s._step_index=0; s.num_inference_steps=4
    go("picture",s,s.sigmas,coded(p).double()+latent(22,32,32)*float(s.sigmas[0]),5.,.5)
if "run" in W: run()

# ---- the net that follows edges: it sees 0 to 1, white lines on black
def lines(h,w):
    y,x=torch.meshgrid(torch.arange(h),torch.arange(w),indexing="ij"); far=((x-w*.55)**2+(y-h*.45)**2).double().sqrt()
    on=((far-h*.3).abs()<1.5)|((y-h*.8).abs()<1.5)|(((x+y)-h*.6).abs()<1.5)|(((x-w//8).abs()<2)&(y>h//3))
    return on.float()[None,None].repeat(1,3,1,1)*torch.tensor([1.,.9,.8])[None,:,None,None]      # colours, so that their order counts
def edges():
    from diffusers import T2IAdapter
    a=T2IAdapter.from_pretrained(os.path.join(os.path.dirname(M[:-1]),"sdxl-canny-adapter"),variant="fp16",torch_dtype=torch.float32,local_files_only=True)
    p=lines(256,320); put("edges_picture",last(p*2-1)); seen=[v*.8 for v in a(p)]; assert len(seen)==4
    for i,v in enumerate(seen): put(f"edges_{i}",last(v)); print("edges",tuple(v.shape),f"{float(v.std()):.3f}")
    put("edges_unet",last(eps(P.unet,latent(11,32,40),601.,SAID,32,40,seen)))
    p=lines(256,256); put("edges_square",last(p*2-1)); seen=[v*.8 for v in a(p)]
    s=E.from_config(C); s.set_timesteps(4); s.sigmas=s.sigmas.double(); s._step_index=0
    go("edges",s,s.sigmas,latent(24,32,32)*math.sqrt(float(s.sigmas[0])**2+1),5.,0.,seen,2)
if "edges" in W: edges(); print("edges")
