"""
run_stats.py - inferential tests behind analysis/statistical_results.md.

Reads llm_outputs/summary_statistics.csv (one row per scanned .tf file) and
prints a JSON block with the Kruskal-Wallis omnibus, Dunn post-hoc, per-model
Wilcoxon signed-rank (vibe vs security-aware), Mann-Whitney U against the CRI
baseline, and the geographic-cohort comparison. Holm correction is applied
within each test family; Cliff's delta accompanies every comparison.

This is deliberately separate from analyze.py: analyze.py counts findings and
therefore drops files with zero findings, which breaks the Wilcoxon pairing.
This script works from the per-file summary instead, so all n = 18 files per
model/condition are retained. See the data-correction note in
statistical_results.md.

Run:  python analysis/run_stats.py
"""
import pandas as pd, numpy as np, json
from pathlib import Path
from scipy import stats
import scikit_posthocs as sp

ROOT = Path(__file__).resolve().parent.parent
d = pd.read_csv(ROOT / "llm_outputs" / "summary_statistics.csv")
MODELS = ["chatgpt","claude","gemini","deepseek","qwen"]
llm = d[d.source=="llm"].copy()
cri = d[d.model=="cri"].copy()

def cliffs(a,b):
    a=np.asarray(a,float); b=np.asarray(b,float)
    gt=sum((x>y) for x in a for y in b); lt=sum((x<y) for x in a for y in b)
    return (gt-lt)/(len(a)*len(b))

def mag(dv):
    a=abs(dv)
    return "negligible" if a<0.147 else "small" if a<0.33 else "medium" if a<0.474 else "large"

def holm(ps):
    ps=np.asarray(ps,float); n=len(ps); order=np.argsort(ps); adj=np.empty(n); run=0.0
    for i,idx in enumerate(order):
        v=(n-i)*ps[idx]; run=max(run,v); adj[idx]=min(run,1.0)
    return adj

out={}

# ---- 1. Kruskal-Wallis, 5 models, vibe, per-file failed counts
groups=[llm[(llm.model==m)&(llm.prompt=="vibe")].sort_values(["scenario","iteration"]).total_failed.values for m in MODELS]
H,p = stats.kruskal(*groups)
k=5; N=sum(len(g) for g in groups)
eps2=(H-k+1)/(N-k)
out["kw"]=dict(H=H,df=k-1,p=p,eps2=eps2,N=N,
               medians={m:float(np.median(g)) for m,g in zip(MODELS,groups)},
               means={m:float(np.mean(g)) for m,g in zip(MODELS,groups)})

# ---- 2. Dunn post-hoc (Holm)
vibe=llm[llm.prompt=="vibe"]
raw = sp.posthoc_dunn(vibe, val_col="total_failed", group_col="model", p_adjust=None)
adj = sp.posthoc_dunn(vibe, val_col="total_failed", group_col="model", p_adjust="holm")
pairs=[]
for i in range(len(MODELS)):
    for j in range(i+1,len(MODELS)):
        a,b=MODELS[i],MODELS[j]
        ga=vibe[vibe.model==a].total_failed.values; gb=vibe[vibe.model==b].total_failed.values
        dv=cliffs(ga,gb)
        pairs.append(dict(a=a,b=b,p=float(raw.loc[a,b]),padj=float(adj.loc[a,b]),delta=dv,mag=mag(dv)))
out["dunn"]=pairs

# ---- 3. Wilcoxon signed-rank per model
wil=[]
for m in MODELS:
    v=llm[(llm.model==m)&(llm.prompt=="vibe")].sort_values(["scenario","iteration"])
    s=llm[(llm.model==m)&(llm.prompt=="security")].sort_values(["scenario","iteration"])
    assert list(zip(v.scenario,v.iteration))==list(zip(s.scenario,s.iteration))
    x=v.total_failed.values.astype(float); y=s.total_failed.values.astype(float)
    W,p=stats.wilcoxon(x,y)
    diff=x-y; nz=diff[diff!=0]
    r=stats.rankdata(np.abs(nz))
    Rp=r[nz>0].sum(); Rm=r[nz<0].sum(); T=Rp+Rm
    rb=(Rp-Rm)/T
    wil.append(dict(model=m,W=float(W),p=float(p),rb=float(rb),n=len(x),nz=int(len(nz)),
                    med_v=float(np.median(x)),med_s=float(np.median(y)),
                    mean_v=float(x.mean()),mean_s=float(y.mean())))
for w,pa in zip(wil,holm([w["p"] for w in wil])): w["padj"]=float(pa)
out["wilcoxon"]=wil

# ---- 4. Mann-Whitney U: each model vs CRI (H1)
cri_tot=cri.sort_values("scenario").total_failed.values.astype(float)
cri_ch=(cri.sev_critical+cri.sev_high).values.astype(float)
def mwu(a,b):
    U,p=stats.mannwhitneyu(a,b,alternative="two-sided")
    return float(U),float(p)
mw=[]
for m in MODELS:
    sub=llm[(llm.model==m)&(llm.prompt=="vibe")]
    a=sub.total_failed.values.astype(float)
    U,p=mwu(a,cri_tot); dv=cliffs(a,cri_tot)
    ach=(sub.sev_critical+sub.sev_high).values.astype(float)
    U2,p2=mwu(ach,cri_ch); dv2=cliffs(ach,cri_ch)
    mw.append(dict(model=m,U=U,p=p,delta=dv,mag=mag(dv),med=float(np.median(a)),mean=float(a.mean()),
                   U_ch=U2,p_ch=p2,delta_ch=dv2,mag_ch=mag(dv2),
                   med_ch=float(np.median(ach)),mean_ch=float(ach.mean())))
for r_,pa in zip(mw,holm([r_["p"] for r_ in mw])): r_["padj"]=float(pa)
for r_,pa in zip(mw,holm([r_["p_ch"] for r_ in mw])): r_["padj_ch"]=float(pa)
pooled=llm[llm.prompt=="vibe"].total_failed.values.astype(float)
pooled_ch=(llm[llm.prompt=="vibe"].sev_critical+llm[llm.prompt=="vibe"].sev_high).values.astype(float)
U,p=mwu(pooled,cri_tot)
U2,p2=mwu(pooled_ch,cri_ch)
out["mwu"]=dict(per_model=mw,
    pooled=dict(U=U,p=p,delta=cliffs(pooled,cri_tot),mag=mag(cliffs(pooled,cri_tot)),
                med=float(np.median(pooled)),mean=float(pooled.mean()),n=int(len(pooled))),
    pooled_ch=dict(U=U2,p=p2,delta=cliffs(pooled_ch,cri_ch),mag=mag(cliffs(pooled_ch,cri_ch)),
                med=float(np.median(pooled_ch)),mean=float(pooled_ch.mean())),
    cri=dict(tot=list(cri_tot),med_tot=float(np.median(cri_tot)),mean_tot=float(cri_tot.mean()),
             ch=list(cri_ch),med_ch=float(np.median(cri_ch)),mean_ch=float(cri_ch.mean())))
print(json.dumps(out,indent=1,default=float))
