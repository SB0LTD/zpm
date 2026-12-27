# The same numbers as vref.py, from the real weights. Run it in scratchpad/image: python wanreal.py vae|dit
import re,sys,json,numpy as np,torch
torch.manual_seed(5); torch.set_num_threads(8); torch.set_grad_enabled(False)
src=open("vref.py",encoding="utf8").read(); M="C:/Just-Things/Projects/Models/wan2.2-ti2v-5b/"; O="vid/rref/"
def out(n,x): np.asarray(x.detach().contiguous().float().numpy(),dtype=np.float32).tofile(O+n+".f32")
def last(x): return x[0].permute(1,2,3,0)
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
from safetensors.torch import load_file
if sys.argv[1]=="vae":
    from diffusers import AutoencoderKLWan
    exec(src[src.index("def vn(k):"):src.index("sd={vn(k)")])
    c={k:v for k,v in json.load(open(M+"vae.json")).items() if k[0]!="_"}
    v=AutoencoderKLWan(**{k:x for k,x in c.items() if k!="clip_output"}).eval(); f=load_file(M+"vae.safetensors")
    v.load_state_dict({k:f.pop(vn(k)).float() for k in v.state_dict()},strict=True); print("left over",list(f))
    A=torch.tensor(c["latents_mean"]).view(1,-1,1,1,1);D=torch.tensor(c["latents_std"]).view(1,-1,1,1,1)
    from PIL import Image
    i=Image.open("out/e5/2/1.png").convert("RGB").resize((96,64)); p=torch.tensor(np.array(i)).float().permute(2,0,1)/127.5-1
    p=torch.stack([torch.roll(p,k,2) for k in range(13)],1)[None]; out("enc_in",last(p))
    z=(v.encode(p).latent_dist.mode()-A)/D; out("enc_out",last(z)); print("latents",z.shape,z.mean(),z.std())
    out("dec_in",last(z)); d=v.decode(z*D+A).sample; out("dec_out",last(d)); print("back",d.shape,(d-p).abs().mean(),d.abs().max())
else:
    from diffusers import WanTransformer3DModel,GGUFQuantizationConfig
    w=WanTransformer3DModel.from_single_file(M+"transformer.gguf",config="vid/cfg",quantization_config=GGUFQuantizationConfig(compute_dtype=torch.float32),torch_dtype=torch.float32).eval()
    x=torch.randn(1,48,3,8,12); txt=torch.zeros(1,512,4096); txt[0,:200]=torch.from_numpy(np.fromfile(O+"text_out.f32",dtype=np.float32).reshape(200,4096)); out("dit_in",last(x))
    t=torch.full((1,72),757.)
    go=lambda t: w(hidden_states=x,timestep=t,encoder_hidden_states=txt).sample
    one=torch.tensor([757.]); a=go(one); out("dit_plain",last(a)); print(a.std())
    t[0,:24]=0; b=go(t); out("dit_still",last(b)); out("dit_lora",last(b)); print(b.std())
    with short(w): yard("dit_plain",a,go(one)); c=go(t); yard("dit_still",b,c); yard("dit_lora",b,c)
