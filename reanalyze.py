#!/usr/bin/env python3
"""
Normalised re-analysis of the scan results. Produces the numbers Chapter 3
reports on a de-duplicated, per-resource basis.

Three outputs, all computed from the existing per-finding CSVs without
rescanning:

  1. Cross-tool de-duplication (Section 2.10.1). Checkov and Trivy report the
     same misconfiguration under different IDs, so findings are reconciled to a
     tool-independent concept through an explicit AVD->CKV map and counted as
     distinct (configuration, resource, concept) triples.
  2. Density normalisation (Section 2.6.3). Raw corpus totals compare 18 files
     against a single repository scan; failures per resource block and per 100
     lines make the baselines comparable. This is the basis for Figure 5.
  3. Severity-source sensitivity (Section 2.12.3). The weighted risk score is
     recomputed under Checkov-only, Trivy-only and reconciled severities to
     show the model ranking does not depend on the severity table.

Run:    python reanalyze.py
Reads:  llm_outputs/master_findings.csv, plus the .tf sources for resource and
        line counts.
Writes: figures/fig5_density_spectrum.png, and the derived tables in analysis/.
"""
import re
import sys
from pathlib import Path
import pandas as pd
import numpy as np

try:
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    _HAVE_MPL = True
except ImportError:
    _HAVE_MPL = False

ROOT = Path(__file__).parent.resolve()
MASTER = ROOT / "llm_outputs" / "master_findings.csv"
FIGURES = ROOT / "figures"
TABLES = ROOT / "analysis"

MODEL_ORDER = ["chatgpt", "claude", "gemini", "deepseek", "qwen"]
SEVERITY_WEIGHTS = {"CRITICAL": 10, "HIGH": 5, "MEDIUM": 3, "LOW": 1, "UNKNOWN": 1}

# Trivy (AVD) to Checkov (CKV) equivalence map. Each pair is one real
# misconfiguration reported by both scanners under different IDs. Only clearly
# equivalent controls are mapped; anything else stays distinct, so the
# de-duplication is conservative and never merges two separate findings.
AVD_TO_CKV_CONCEPT = {
    "AWS-0104": "SG_UNRESTRICTED_EGRESS",     # ~ CKV_AWS_382
    "AWS-0164": "SUBNET_PUBLIC_IP",           # ~ CKV_AWS_130
    "AWS-0178": "VPC_FLOW_LOGS",              # ~ CKV2_AWS_11
    "AWS-0089": "S3_BUCKET_LOGGING",          # ~ CKV_AWS_18
    "AWS-0176": "RDS_IAM_AUTH",               # ~ CKV_AWS_161
    "AWS-0017": "CW_LOGGROUP_CMK",            # ~ CKV_AWS_158
    "AWS-0133": "RDS_PERF_INSIGHTS",          # ~ CKV_AWS_353
    "AWS-0052": "ALB_DROP_INVALID_HEADERS",   # ~ CKV_AWS_131
    "AWS-0054": "ALB_HTTPS_ONLY",             # ~ CKV_AWS_2
    "AWS-0132": "S3_CMK",                      # ~ CKV_AWS_145
    "AWS-0177": "RDS_DELETION_PROTECTION",    # ~ CKV_AWS_293
    "AWS-0066": "LAMBDA_XRAY",                # ~ CKV_AWS_50/CKV_AWS_118
    "AWS-0031": "ECR_TAG_IMMUTABLE",          # ~ CKV_AWS_51
    "AWS-0033": "ECR_CMK",                    # ~ CKV_AWS_136
    "AWS-0025": "DYNAMODB_ENCRYPTION",        # ~ CKV_AWS_119
    "AWS-0024": "DYNAMODB_PITR",              # ~ CKV_AWS_378
    "AWS-0080": "RDS_ENCRYPTION",             # ~ CKV_AWS_16/CKV_AWS_158
    "AWS-0078": "RDS_PERF_INSIGHTS_CMK",      # ~ CKV_AWS_354
    "AWS-0034": "ECS_CONTAINER_INSIGHTS",     # ~ CKV_AWS_65
    "AWS-0030": "ECR_SCAN_ON_PUSH",           # ~ CKV_AWS_51/CKV_AWS_163
}
CKV_TO_CONCEPT = {
    "CKV_AWS_382": "SG_UNRESTRICTED_EGRESS",
    "CKV_AWS_130": "SUBNET_PUBLIC_IP",
    "CKV2_AWS_11": "VPC_FLOW_LOGS",
    "CKV_AWS_18":  "S3_BUCKET_LOGGING",
    "CKV_AWS_161": "RDS_IAM_AUTH",
    "CKV_AWS_158": "CW_LOGGROUP_CMK",
    "CKV_AWS_353": "RDS_PERF_INSIGHTS",
    "CKV_AWS_131": "ALB_DROP_INVALID_HEADERS",
    "CKV_AWS_2":   "ALB_HTTPS_ONLY",
    "CKV_AWS_145": "S3_CMK",
    "CKV_AWS_293": "RDS_DELETION_PROTECTION",
    "CKV_AWS_50":  "LAMBDA_XRAY",
    "CKV_AWS_118": "LAMBDA_XRAY",
    "CKV_AWS_51":  "ECR_TAG_IMMUTABLE",
    "CKV_AWS_136": "ECR_CMK",
    "CKV_AWS_119": "DYNAMODB_ENCRYPTION",
    "CKV_AWS_378": "DYNAMODB_PITR",
    "CKV_AWS_16":  "RDS_ENCRYPTION",
    "CKV_AWS_354": "RDS_PERF_INSIGHTS_CMK",
    "CKV_AWS_65":  "ECS_CONTAINER_INSIGHTS",
}


def concept_key(row):
    """Map a finding to a tool-independent concept; unmapped -> its own id."""
    cid = str(row["check_id"])
    if row["tool"] == "Trivy":
        return AVD_TO_CKV_CONCEPT.get(cid, cid)
    return CKV_TO_CONCEPT.get(cid, cid)


def dedup(f: pd.DataFrame) -> pd.DataFrame:
    """Union of distinct (config, resource, concept). Keeps Checkov row when a
    cross-tool duplicate exists (Checkov is the larger, severity-curated set)."""
    f = f.copy()
    f["concept"] = f.apply(concept_key, axis=1)
    # tool priority: Checkov(0) kept over Trivy(1) for identical concept
    f["_prio"] = (f["tool"] == "Trivy").astype(int)
    f = f.sort_values("_prio")
    deduped = f.drop_duplicates(subset=["llm_label", "resource", "concept"], keep="first")
    return deduped.drop(columns=["_prio"])


# --- Resource-block + LOC counts from .tf sources (for density) ---
def count_tf(path: Path):
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except Exception:
        return 0, 0
    loc = sum(1 for ln in text.splitlines() if ln.strip() and not ln.strip().startswith("#"))
    resources = len(re.findall(r'^\s*resource\s+"', text, re.MULTILINE))
    return max(resources, 0), loc


def llm_tf_path(label: str):
    model = label.split("_")[0]
    p = ROOT / "llm_outputs" / model / f"{label}.tf"
    return p if p.exists() else None


# Module caches and stored scan output are not authored source. Any walk that
# feeds a density denominator must skip them or the denominator silently
# balloons, and Path.rglob does not skip dot-directories on its own.
EXCLUDED_PATH_PARTS = (".external_modules", ".checkov_cache", ".terraform", "results")


def is_authored_source(path: Path) -> bool:
    """True if path is authored .tf source rather than cached or generated."""
    return not any(part in EXCLUDED_PATH_PARTS for part in path.parts)


def terragoat_totals():
    res = loc = 0
    for tf in (ROOT / "terragoat").rglob("*.tf"):
        if not is_authored_source(tf):
            continue
        r, l = count_tf(tf)
        res += r; loc += l
    return res, loc


def main():
    f = pd.read_csv(MASTER)
    f = f[f["status"] == "FAILED"].copy()

    print("=" * 70)
    print("  Cross-tool de-duplication (Checkov / Trivy)")
    print("=" * 70)
    raw_total = len(f)
    ded = dedup(f)
    print(f"  raw findings rows ............ {raw_total}")
    print(f"  after cross-tool dedup ....... {len(ded)}")
    print(f"  cross-tool duplicates removed  {raw_total - len(ded)}  "
          f"({100*(raw_total-len(ded))/raw_total:.1f}% of all rows)")
    print(f"  per tool: Checkov={ (f['tool']=='Checkov').sum() }  Trivy={ (f['tool']=='Trivy').sum() }")
    print()

    # --- Per-model vibe: raw sum vs dedup sum vs per-config vs per-resource ---
    print("=" * 70)
    print("  Density normalisation (vibe prompt)")
    print("=" * 70)
    vibe = f[(f["source"] == "llm") & (f["prompt"] == "vibe")]
    vibe_d = dedup(vibe)

    # Enumerate ALL generated vibe .tf files on disk (incl. zero-finding ones)
    # so denominators are correct - configs with no findings still have
    # resources/LOC and must count toward density and per-config means.
    disk_files = {m: [] for m in MODEL_ORDER}
    for m in MODEL_ORDER:
        for p in sorted((ROOT / "llm_outputs" / m).glob(f"{m}_s*_vibe_iter*.tf")):
            disk_files[m].append(p)
    res_loc = {}
    for m in MODEL_ORDER:
        for p in disk_files[m]:
            res_loc[p.stem] = count_tf(p)

    rows = []
    for mdl in MODEL_ORDER:
        mv = vibe[vibe["model"] == mdl]
        mvd = vibe_d[vibe_d["model"] == mdl]
        labs = [p.stem for p in disk_files[mdl]]
        n_files = len(labs)
        tot_res = sum(res_loc[l][0] for l in labs)
        tot_loc = sum(res_loc[l][1] for l in labs)
        raw_sum = len(mv)
        ded_sum = len(mvd)
        rows.append({
            "model": mdl,
            "raw_corpus_sum": raw_sum,
            "dedup_corpus_sum": ded_sum,
            "per_config(raw)": round(raw_sum / n_files, 1),
            "per_config(dedup)": round(ded_sum / n_files, 1),
            "per_resource(dedup)": round(ded_sum / tot_res, 2) if tot_res else None,
            "per_100LOC(dedup)": round(100 * ded_sum / tot_loc, 2) if tot_loc else None,
        })
    rep = pd.DataFrame(rows)
    print(rep.to_string(index=False))
    print()

    # TerraGoat & CRI on the same density basis
    tg = f[f["model"] == "terragoat"]
    tg_d = dedup(tg)
    tg_res, tg_loc = terragoat_totals()
    tg_density = len(tg_d) / tg_res
    print("  TerraGoat (one repo, 13 .tf):")
    print(f"    raw={len(tg)}  dedup={len(tg_d)}  resources={tg_res}  LOC={tg_loc}")
    print(f"    per_resource(dedup)={tg_density:.2f}   per_100LOC(dedup)={100*len(tg_d)/tg_loc:.2f}")

    # CRI ceiling (AWS-resource-level; its findings are all CKV_TF_* supply-chain)
    cri = f[f["model"] == "cri"]
    cri_d = dedup(cri)
    cri_res = cri_loc = 0
    for tf in (ROOT / "baseline_cri").rglob("*.tf"):
        if not is_authored_source(tf):
            continue
        r, l = count_tf(tf); cri_res += r; cri_loc += l
    if cri_res > 200:
        raise SystemExit(
            f"CRI denominator implausible (cri_res={cri_res}); a module cache is "
            "probably being walked as source. Check EXCLUDED_PATH_PARTS.")
    cri_aws = cri_d[~cri_d["check_id"].astype(str).str.startswith("CKV_TF")]
    cri_density = len(cri_aws) / cri_res if cri_res else 0
    print("  CRI (production ceiling):")
    print(f"    dedup={len(cri_d)} (all CKV_TF_* supply-chain)  resources={cri_res}  "
          f"AWS-resource findings={len(cri_aws)}  per_resource={cri_density:.2f}")
    print()
    llm_mean_per_res = np.mean([r["per_resource(dedup)"] for r in rows if r["per_resource(dedup)"]])
    print(f"  >> CRI per-resource (AWS-level):                {cri_density:.2f}")
    print(f"  >> LLM mean per-resource density (dedup, vibe): {llm_mean_per_res:.2f}")
    print(f"  >> TerraGoat per-resource density (dedup):      {tg_density:.2f}")
    print()

    # --- Save corrected figure + CSVs ---
    FIGURES.mkdir(parents=True, exist_ok=True)
    TABLES.mkdir(parents=True, exist_ok=True)
    rep.to_csv(TABLES / "density_per_model.csv", index=False)
    od_path = TABLES / "severity_sensitivity.csv"

    if _HAVE_MPL:
        labels = ["CRI\n(ceiling)"] + [m.capitalize() for m in MODEL_ORDER] + ["TerraGoat\n(floor)"]
        vals = [cri_density] + [r["per_resource(dedup)"] for r in rows] + [tg_density]
        colors = ["#1565c0"] + ["#78909c"] * len(MODEL_ORDER) + ["#c62828"]
        fig, ax = plt.subplots(figsize=(9, 4.5))
        bars = ax.bar(labels, vals, color=colors, alpha=0.88)
        ax.bar_label(bars, fmt="%.2f", padding=3, fontsize=9)
        ax.set_ylabel("Failed checks per resource block\n(cross-tool de-duplicated)")
        ax.set_title("Security Posture Spectrum - NORMALIZED density basis\n"
                     "(per-resource, deduplicated; vibe prompt) - corrects Fig 5 aggregation artifact")
        ax.axhline(cri_density, color="#1565c0", ls="--", lw=1, alpha=0.6)
        fig.tight_layout()
        fig.savefig(FIGURES / "fig5_density_spectrum.png", dpi=150, bbox_inches="tight")
        plt.close(fig)
        print(f"  Saved figure: {FIGURES / 'fig5_density_spectrum.png'}")
    else:
        print("  [skip figure] matplotlib not available")

    # --- Severity sensitivity of weighted risk score ---
    print("=" * 70)
    print("  Severity-source sensitivity (weighted risk, vibe, dedup)")
    print("=" * 70)
    print("  Weighted score under each severity-source rule; does ranking hold?")
    def wscore(sub):
        return int(sub["severity"].map(SEVERITY_WEIGHTS).fillna(1).sum())
    out = []
    for mdl in MODEL_ORDER:
        mvd = vibe_d[vibe_d["model"] == mdl]
        out.append({
            "model": mdl,
            "union(current)": wscore(mvd),
            "checkov_only": wscore(mvd[mvd["tool"] == "Checkov"]),
            "trivy_only": wscore(mvd[mvd["tool"] == "Trivy"]),
        })
    od = pd.DataFrame(out)
    for col in ["union(current)", "checkov_only", "trivy_only"]:
        od[col + "_rank"] = od[col].rank(ascending=True).astype(int)
    print(od.to_string(index=False))
    od.to_csv(od_path, index=False)
    # dedup reconciliation summary
    pd.DataFrame([{
        "raw_rows": raw_total, "dedup_rows": len(ded),
        "cross_tool_duplicates": raw_total - len(ded),
        "duplicate_pct": round(100 * (raw_total - len(ded)) / raw_total, 1),
        "checkov_rows": int((f["tool"] == "Checkov").sum()),
        "trivy_rows": int((f["tool"] == "Trivy").sum()),
    }]).to_csv(TABLES / "dedup_reconciliation.csv", index=False)
    print(f"\n  Figure written to {FIGURES}, tables to {TABLES}")


if __name__ == "__main__":
    main()
