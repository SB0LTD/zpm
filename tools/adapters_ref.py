# Files for `image_check ANY_FOLDER OUT_FOLDER adapters`: one matrix of 96 outputs and 64 inputs with a change of each kind,
# and the matrix with the change of the makers' own libraries in it, at strengths of 1 and 0.7.
#   python adapters_ref.py OUT_FOLDER          (needs torch, safetensors, peft, lycoris-lora)
# LyCORIS (Apache-2.0) writes LoRA, LoHa and LoKr, each also with lengths (DoRA) by outputs and by inputs; PEFT
# (Apache-2.0) writes LoRA with a magnitude vector, whose strength is always 1.
import sys,os,torch
from safetensors.torch import save_file
from lycoris.modules.locon import LoConModule
from lycoris.modules.loha import LohaModule
from lycoris.modules.lokr import LokrModule
from peft import LoraConfig,get_peft_model
O=sys.argv[1].rstrip("/\\")+"/"; os.makedirs(O,exist_ok=True); torch.manual_seed(6)
H,W=96,64; T={}
def put(n,x): x.detach().float().contiguous().numpy().astype("<f4").tofile(O+n+".f32")
base=torch.randn(H,W)*.3; put("adapters_base",base)
def layer():
    m=torch.nn.Linear(W,H,bias=False); m.weight.data.copy_(base); return m
def shake(m):
    # What begins as zeros would change nothing.
    for n,p in m.named_parameters():
        if "org_module" not in n and "base_layer" not in n and "dora" not in n and "magnitude" not in n: p.data.normal_(std=.4)
made={"lora":(LoConModule,{}),"loha":(LohaModule,{}),"lokr":(LokrModule,{"factor":8}),"lokr_whole":(LokrModule,{"factor":8,"full_matrix":True})}
for name,(kind,more) in made.items():
    for end,own in (("",{}),("_rows",{"weight_decompose":True,"wd_on_out":True}),("_columns",{"weight_decompose":True,"wd_on_out":False})):
        m=kind("x",layer(),multiplier=1.0,lora_dim=4,alpha=2,**more,**own); shake(m)
        if hasattr(m,"dora_scale"): m.dora_scale.data.mul_(1.3)
        n=name+end
        for k,v in m.state_dict().items():
            if "org_module" not in k: T[n+"."+k]=v.detach().clone().contiguous()
        # As `forward` has it. (get_merged_weight of 4.1.3 multiplies LoHa and LoKr by alpha/rank twice.) With lengths and a
        # strength below 1, LyCORIS keeps the whole change even at 0; here the change is times the strength too, so 0 changes nothing.
        change=(m.get_diff_weight(multiplier=1)[0] if kind is LoConModule else m.get_weight((H,W))).reshape(H,W)
        for strength in (1.0,.7):
            x=base+change*strength
            put(f"adapters_{n}_{int(strength*10)}",m.apply_weight_decompose(x,strength) if hasattr(m,"dora_scale") else x)
class Net(torch.nn.Module):
    def __init__(s): super().__init__(); s.x=layer()
    def forward(s,x): return s.x(x)
m=get_peft_model(Net(),LoraConfig(r=4,lora_alpha=2,target_modules=["x"],use_dora=True)); shake(m)
x=m.base_model.model.x; x.lora_magnitude_vector["default"].weight.data.mul_(1.2)
T["peft.lora_A.weight"]=x.lora_A["default"].weight.detach().clone(); T["peft.lora_B.weight"]=x.lora_B["default"].weight.detach().clone()
T["peft.lora_magnitude_vector"]=x.lora_magnitude_vector["default"].weight.detach().clone(); T["peft.alpha"]=torch.tensor(2.0)
x.merge(); put("adapters_peft_10",x.base_layer.weight)
save_file(T,O+"adapters_small.safetensors")
print("\n".join(f"{k} {tuple(v.shape)}" for k,v in T.items()))
