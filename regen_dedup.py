#!/usr/bin/env python3
"""
Redraw the count-based figures on the cross-tool de-duplicated dataset.

analyze.py draws its figures from the raw findings, in which one
misconfiguration flagged by both Checkov and Trivy counts twice. This script
applies the reconciliation from reanalyze.py and calls the same chart functions
in analyze.py, so styling is identical and only the underlying counts change.
These are the figures the thesis reports (Figures 1-4 and 6-13); Figure 5 comes
from reanalyze.py.

It also prints a raw-versus-deduplicated comparison of every number quoted in
Chapter 3, so each can be checked against the text.

Run:  python regen_dedup.py
Out:  figures/ and a comparison report on stdout
"""
import importlib.util
from pathlib import Path
import pandas as pd
import numpy as np
import reanalyze as R

ROOT = Path(__file__).parent.resolve()

# import analyze.py as a module so we can call its chart functions
spec = importlib.util.spec_from_file_location("analyze", ROOT / "analyze.py")
az = importlib.util.module_from_spec(spec)
spec.loader.exec_module(az)

MODEL_ORDER = az.MODEL_ORDER
WEIGHTS = az.SEVERITY_WEIGHTS

master = pd.read_csv(ROOT / "llm_outputs" / "master_findings.csv")
failed = master[master["status"] == "FAILED"].copy()
nonfailed = master[master["status"] != "FAILED"].copy()

ded_failed = R.dedup(failed)
ded_master = pd.concat([ded_failed, nonfailed], ignore_index=True)

OUT = ROOT / "figures"
OUT.mkdir(parents=True, exist_ok=True)

# --- Regenerate figures (dedup basis) ---
print("Regenerating figures on the de-duplicated basis -> figures/")
az.fig1_total_by_model(ded_master, OUT)
az.fig2_severity_heatmap(ded_master, OUT)
az.fig3_scenario_heatmap(ded_master, OUT)
az.fig6_category_heatmap(ded_master, OUT)
az.fig8_geo_comparison(ded_master, OUT)
az.fig9_severity_before_after(ded_master, OUT)
az.fig10_category_totals(ded_master, OUT)
az.fig11_omission_vs_commission(ded_master, OUT)
az.fig13_weighted_risk_score(ded_master, OUT)
# regenerate the "stable" ones too, for a fully consistent folder
az.fig4_prompt_improvement(ded_master, OUT)
az.fig7_iteration_variance(ded_master, OUT)
az.fig12_per_scenario_ranking(ded_master, OUT)


# --- Verification: RAW vs DEDUP for every quoted number ---
def fcount(df, prompt=None, model=None, source="llm"):
    d = df[df["status"] == "FAILED"]
    if source:
        d = d[d["source"] == source]
    if prompt:
        d = d[d["prompt"] == prompt]
    if model:
        d = d[d["model"] == model]
    return len(d)


def sev_counts(df, prompt, scope_all=False):
    d = df[(df["status"] == "FAILED")]
    if not scope_all:
        d = d[d["source"] == "llm"]
    if prompt:
        d = d[d["prompt"] == prompt]
    return d["severity"].value_counts().to_dict()


def weighted(df, prompt, model):
    d = df[(df["status"] == "FAILED") & (df["source"] == "llm") &
           (df["prompt"] == prompt) & (df["model"] == model)]
    return int(d["severity"].map(WEIGHTS).fillna(1).sum())


def banner(t):
    print("\n" + "=" * 72 + f"\n  {t}\n" + "=" * 72)


banner("FIG 1 / 3.3 - per-model totals (RAW -> DEDUP)")
for p in ["vibe", "security"]:
    print(f"  -- {p} --")
    for m in MODEL_ORDER:
        print(f"    {m:9} {fcount(master,p,m):>4} -> {fcount(ded_master,p,m):>4}")

banner("FIG 4 / 3.6 - security-aware % reduction (RAW -> DEDUP)")
for m in MODEL_ORDER:
    rv, rs = fcount(master, "vibe", m), fcount(master, "security", m)
    dv, ds = fcount(ded_master, "vibe", m), fcount(ded_master, "security", m)
    rr = 100 * (rv - rs) / rv if rv else 0
    dr = 100 * (dv - ds) / dv if dv else 0
    print(f"    {m:9} {rr:5.1f}% -> {dr:5.1f}%")

banner("FIG 2 / 3.4 - severity totals across ALL findings (RAW -> DEDUP)")
ra = master[master["status"] == "FAILED"]["severity"].value_counts().to_dict()
da = ded_master[ded_master["status"] == "FAILED"]["severity"].value_counts().to_dict()
for s in ["CRITICAL", "HIGH", "MEDIUM", "LOW"]:
    print(f"    {s:9} {ra.get(s,0):>4} -> {da.get(s,0):>4}")

banner("FIG 6 & 10 / 3.8, 3.12 - category totals (vibe) (RAW -> DEDUP)")
rv = master[(master.status=="FAILED")&(master.source=="llm")&(master.prompt=="vibe")]
dv = ded_master[(ded_master.status=="FAILED")&(ded_master.source=="llm")&(ded_master.prompt=="vibe")]
rc = rv.groupby("category").size(); dc = dv.groupby("category").size()
for c in rc.sort_values(ascending=False).index:
    print(f"    {c:12} {int(rc.get(c,0)):>4} -> {int(dc.get(c,0)):>4}")

banner("FIG 11 / 3.13 - omission vs commission (vibe) (RAW -> DEDUP)")
for name, d in [("RAW", rv), ("DEDUP", dv)]:
    mode = d["check_id"].fillna("").apply(az._failure_mode).value_counts()
    tot = mode.sum(); om = mode.get("Omission", 0); co = mode.get("Commission", 0)
    print(f"    {name:6} omission={om} ({100*om/tot:.0f}%)  commission={co} ({100*co/tot:.0f}%)")

banner("FIG 13 / 3.15 - weighted risk score (RAW -> DEDUP) + ratio to CRI(60)")
cri_w = int(ded_master[(ded_master.status=="FAILED")&(ded_master.model=="cri")]
            ["severity"].map(WEIGHTS).fillna(1).sum())
print(f"    CRI weighted (dedup) = {cri_w}")
for p in ["vibe", "security"]:
    print(f"  -- {p} --")
    for m in MODEL_ORDER:
        rw = int(master[(master.status=="FAILED")&(master.source=="llm")&
                 (master.prompt==p)&(master.model==m)]["severity"].map(WEIGHTS).fillna(1).sum())
        dw = weighted(ded_master, p, m)
        ratio = dw / cri_w if cri_w else 0
        print(f"    {m:9} {rw:>5} -> {dw:>5}   ({ratio:.1f}x CRI)")

banner("FIG 9 / 3.11 - does CRITICAL persist under security prompt? (DEDUP)")
for m in MODEL_ORDER:
    d = ded_master[(ded_master.status=="FAILED")&(ded_master.source=="llm")&
                   (ded_master.prompt=="security")&(ded_master.model==m)]
    print(f"    {m:9} CRITICAL(security,dedup) = {(d['severity']=='CRITICAL').sum()}")

banner("FIG 8 / 3.10 - geo group means (vibe) (RAW -> DEDUP)")
for label, grp in [("Western", az.WESTERN_MODELS), ("Chinese", az.CHINESE_MODELS)]:
    rmean = np.mean([fcount(master, "vibe", m) for m in grp])
    dmean = np.mean([fcount(ded_master, "vibe", m) for m in grp])
    print(f"    {label:8} {rmean:6.1f} -> {dmean:6.1f}")

banner("TOTALS")
print(f"    all FAILED rows: {fcount(master, None, None, source=None)} -> "
      f"{fcount(ded_master, None, None, source=None)}")

print("\nDone. Figures in:", OUT)
