# Numbers of the reference for video_check, UniVerse-1 (the clip model that makes the sound along with
# the clip). The reference is its makers' own code: a clone of github.com/Dorniwang/UniVerse-1-code
# (Apache-2.0) at UNIVERSE. Needs torch, diffusers, einops, safetensors, torchaudio, torchvision, librosa.
#   python tools/universe_reference.py UNIVERSE OUT small
#       a small model of random numbers under the makers' names, OUT/model/original.safetensors, and
#       what it says in both passes, OUT/ref
#   python tools/universe_reference.py UNIVERSE OUT sound MODELS
#       the real sound decoder: MODELS/coder.safetensors and MODELS/voice.safetensors (of
#       ACE-Music/ACE-Step-v1-3.5B, music_dcae_f8c8 and music_vocoder), one second of made-up latents
#   python tools/universe_reference.py UNIVERSE OUT listen MODELS
#       umt5-base, MODELS/listener.safetensors, for one text
# Then: video_check OUT/model OUT/ref [--card]
import sys,os,types,json,numpy as np,torch
import torch.nn.functional as F
UNI,OUT,WHAT=sys.argv[1:4]; MODELS=sys.argv[4]+"/" if len(sys.argv)>4 else ""
M=OUT+"/model/"; R=OUT+"/ref/"
for p in (M,R): os.makedirs(p,exist_ok=True)
sys.path.insert(0,UNI)
torch.manual_seed(7); torch.set_num_threads(8); torch.set_grad_enabled(False)
def out(n,x): np.asarray(x.detach().contiguous().float().numpy(),dtype=np.float32).tofile(R+n+".f32")

# Its attention comes from a package that needs CUDA; the arithmetic is the usual one.
def attend(q,k,v):
    return F.scaled_dot_product_attention(q.transpose(1,2),k.transpose(1,2),v.transpose(1,2)).transpose(1,2)
fa=types.ModuleType("fastvideo.models.flash_attn_no_pad")
fa.flash_attn_no_pad=lambda qkv,mask,**k: attend(qkv[:,:,0],qkv[:,:,1],qkv[:,:,2])
fa.flash_attn_kvpacked_func=lambda q,kv,**k: attend(q,kv[:,:,0],kv[:,:,1])
fa.flash_attn_varlen_kvpacked_func=None
sys.modules["fastvideo.models.flash_attn_no_pad"]=fa

if WHAT=="small":
    from fastvideo.models.wan.modeling_universe import UniVerseTransformer3DModel
    from safetensors.torch import save_file
    w=UniVerseTransformer3DModel(num_attention_heads=2,attention_head_dim=128,in_channels=16,out_channels=16,text_dim=64,freq_dim=256,ffn_dim=512,num_layers=2,cross_attn_norm=True,added_kv_proj_dim=256,context_pre_only=True,mel_num_attention_heads=2,mlp_ratio=2.5).eval().float()
    gains=("norm_q.weight","norm_k.weight","norm_added_k.weight","norm_added_q.weight","norm2.weight","norm_mha.weight","norm_ff.weight","after_norm.weight","out.1.weight","early_conv_layers.1.weight")
    for k,p in w.named_parameters():
        p.copy_(torch.randn_like(p)*(.05 if p.ndim>=2 and "table" not in k else .1)+(1 if k.endswith(gains) else 0))
    save_file({k:x.contiguous().clone() for k,x in w.state_dict().items()},M+"original.safetensors")
    f,h,x=4,8,12
    film=torch.randn(1,16,f,h,x); mel=torch.randn(1,8,16,f)
    text=torch.zeros(2,512,64); text[0,:3]=torch.randn(3,64); text[1,:9]=torch.randn(9,64)
    about=torch.randn(1,7,768); said=torch.tensor([[261,259,40,2,95,300,2]])
    t=torch.tensor([757,757]); two=lambda a: torch.cat([a,a])
    none=film.clone(); none[:,:,0]=0
    v,m=w(hidden_states_ref=torch.cat([none[:,:,:1],film[:,:,:1]]),hidden_states_vid=two(film),hidden_states_mel=two(mel),timestep=t,
        encoder_hidden_states_ambient=torch.cat([torch.zeros_like(about),about]),speech_token=torch.cat([torch.zeros_like(said),said]),
        encoder_hidden_states=text,audio_text_attention_mask=torch.ones(2,7),is_cfg=True).sample
    out("heard_film",film[0].permute(1,2,3,0)); out("heard_sound",mel[0].permute(2,1,0))
    out("heard_text",text[1,:9]); out("heard_less",text[0,:3]); out("heard_about",about[0]); out("heard_said",said[0])
    for i,n in enumerate(("alone","asked")):
        out("heard_film_"+n,v[i].permute(1,2,3,0)); out("heard_sound_"+n,m[i].permute(2,1,0))
if WHAT=="sound":
    from diffusers import AutoencoderDC
    from safetensors.torch import load_file
    from fastvideo.models.music_dcae.music_vocoder import ADaMoSHiFiGANV1
    here=lambda n: json.load(open(MODELS+n))
    # The two config.json files, a few hundred bytes each, beside the weights.
    c=AutoencoderDC.from_config(here("coder.json")).eval(); c.load_state_dict(load_file(MODELS+"coder.safetensors"))
    g=ADaMoSHiFiGANV1.from_config(here("voice.json")).eval(); g.load_state_dict(load_file(MODELS+"voice.safetensors"),strict=False)
    z=F.interpolate(torch.randn(1,8,4*4),size=4*16,mode="linear").reshape(1,8,4,16).transpose(2,3)*.8
    out("voice_in",z[0].permute(2,1,0))
    mel=c.decoder(z/0.1786-1.9091)*.5+.5
    mel=mel*14-11
    out("voice_out",g.decode(mel[:,0]).squeeze())
if WHAT=="listen":
    from transformers import UMT5EncoderModel,UMT5Config
    from safetensors.torch import load_file
    e=UMT5EncoderModel(UMT5Config(vocab_size=256384,d_model=768,d_kv=64,d_ff=2048,num_layers=12,num_heads=12,feed_forward_proj="gated-gelu",dropout_rate=0,tie_word_embeddings=False)).eval()
    a=load_file(MODELS+"listener.safetensors"); a["encoder.embed_tokens.weight"]=a["shared.weight"]
    print(e.load_state_dict({k:x.float() for k,x in a.items()},strict=False))
    ids=[4320,533,259,262,5870,1]
    out("listen_ids",torch.tensor(ids)); out("listen_out",e(torch.tensor([ids])).last_hidden_state[0])
