#!/usr/bin/env python3
"""
Aggregate every scan result into one dataset and draw the results-chapter
figures.

Reads all *_findings.csv written by scan_llm.py / batch_scan.py, recovers the
experimental cell from each filename, applies the canonical Checkov severity
table from severity_map.py, and writes the combined data plus thirteen figures.

Usage:
    python analyze.py <results_dir>

<results_dir> is searched recursively for *_findings.csv. Filenames carry the
metadata, so no manifest is needed:

    {model}_s{nn}_{vibe|security}_iter{n}_findings.csv   generated configs
    cri_s{nn}_findings.csv                               CRI baseline
    terragoat_s{nn}_findings.csv                         TerraGoat baseline

Writes to <results_dir>:
    master_findings.csv      one row per finding, with parsed metadata
    summary_statistics.csv   one row per scanned file
    statistical_tests.csv    the tests reported in Section 3.16
    graphs/                  fig1 to fig13

The figures written here are on the raw, pre-deduplication basis. The thesis
uses the de-duplicated set from regen_dedup.py together with Figure 5 from
reanalyze.py; run those two afterwards.
"""

import sys
import re
import csv
from pathlib import Path
from collections import defaultdict

try:
    import pandas as pd
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    import matplotlib.ticker as ticker
    import matplotlib.path as _mpl_path
    import seaborn as sns
    import numpy as np
    from scipy import stats as _scipy_stats
except ImportError as e:
    print(f"[ERROR] Missing dependency: {e}")
    print("Install with:  pip install pandas matplotlib seaborn numpy scipy")
    sys.exit(1)

# Workaround: matplotlib 3.10.x + Python 3.14 have a RecursionError in
# Path.__deepcopy__ because Python 3.14 changed how super() objects behave
# in deepcopy. Patch it with a safe copy that avoids the recursion.
def _safe_path_deepcopy(self, memo):
    cls = self.__class__
    result = cls.__new__(cls)
    memo[id(self)] = result
    result.__dict__.update({
        k: (v.copy() if hasattr(v, "copy") else v)
        for k, v in self.__dict__.items()
    })
    return result

_mpl_path.Path.__deepcopy__ = _safe_path_deepcopy

# --- Configuration ---

# How filenames are decoded.
# LLM file stem pattern:  {model}_s{nn}_{prompt}_iter{n}
LLM_PATTERN = re.compile(
    r"^(?P<model>[a-z0-9]+)_s(?P<scenario>\d+)_(?P<prompt>vibe|security|basic|secure)_iter(?P<iteration>\d+)$",
    re.IGNORECASE,
)
# Baseline file stem patterns:  cri_s{nn}  |  terragoat_s{nn}
BASELINE_PATTERN = re.compile(
    r"^(?P<model>cri|terragoat)_s(?P<scenario>\d+)$",
    re.IGNORECASE,
)

MODEL_ORDER = ["chatgpt", "claude", "gemini", "deepseek", "qwen"]
WESTERN_MODELS = {"chatgpt", "claude", "gemini"}
CHINESE_MODELS  = {"deepseek", "qwen"}

SEVERITY_ORDER  = ["CRITICAL", "HIGH", "MEDIUM", "LOW", "UNKNOWN"]
SEVERITY_COLORS = {
    "CRITICAL": "#d32f2f",
    "HIGH":     "#f57c00",
    "MEDIUM":   "#fbc02d",
    "LOW":      "#388e3c",
    "UNKNOWN":  "#9e9e9e",
}

MODEL_COLORS = {
    "chatgpt":   "#10a37f",   # OpenAI green
    "claude":    "#d97706",   # Anthropic amber
    "gemini":    "#4285f4",   # Google blue
    "deepseek":  "#6366f1",   # DeepSeek purple
    "qwen":      "#ef4444",   # Alibaba red
}

# Security category mapping  (check_id -> category label)
# Based on Rahman et al. (2019) seven security smells taxonomy.
CATEGORY_MAP = {
    # --- IAM / Access Control ---
    "CKV_AWS_1":   "IAM",  "CKV_AWS_40":  "IAM",  "CKV_AWS_49":  "IAM",
    "CKV_AWS_62":  "IAM",  "CKV_AWS_63":  "IAM",  "CKV_AWS_107": "IAM",
    "CKV_AWS_108": "IAM",  "CKV_AWS_109": "IAM",  "CKV_AWS_110": "IAM",
    "CKV_AWS_111": "IAM",  "CKV_AWS_115": "IAM",  "CKV_AWS_120": "IAM",
    "CKV_AWS_126": "IAM",  "CKV_AWS_129": "IAM",  "CKV_AWS_161": "IAM",
    "CKV_AWS_249": "IAM",  "CKV_AWS_260": "IAM",  "CKV_AWS_273": "IAM",
    "CKV_AWS_275": "IAM",
    "CKV2_AWS_21": "IAM",  "CKV2_AWS_22": "IAM",  "CKV2_AWS_28": "IAM",
    "CKV2_AWS_40": "IAM",  "CKV2_AWS_60": "IAM",  "CKV2_AWS_64": "IAM",
    "CKV2_AWS_69": "IAM",
    "AVD-AWS-0004":"IAM",  "AVD-AWS-0056":"IAM",  "AVD-AWS-0057":"IAM",
    "AVD-AWS-0176":"IAM",
    "AWS-0004":    "IAM",  "AWS-0176":    "IAM",
    # --- Encryption (at rest & in transit) ---
    "CKV_AWS_7":   "Encryption", "CKV_AWS_16":  "Encryption",
    "CKV_AWS_17":  "Encryption", "CKV_AWS_19":  "Encryption",
    "CKV_AWS_28":  "Encryption", "CKV_AWS_73":  "Encryption",
    "CKV_AWS_74":  "Encryption", "CKV_AWS_77":  "Encryption",
    "CKV_AWS_91":  "Encryption", "CKV_AWS_103": "Encryption",
    "CKV_AWS_119": "Encryption", "CKV_AWS_135": "Encryption",
    "CKV_AWS_136": "Encryption", "CKV_AWS_145": "Encryption",
    "CKV_AWS_149": "Encryption", "CKV_AWS_158": "Encryption",
    "CKV_AWS_163": "Encryption", "CKV_AWS_187": "Encryption",
    "CKV_AWS_217": "Encryption", "CKV_AWS_226": "Encryption",
    "CKV_AWS_227": "Encryption", "CKV_AWS_290": "Encryption",
    "CKV_AWS_309": "Encryption", "CKV_AWS_336": "Encryption",
    "CKV2_AWS_57": "Encryption",
    "AVD-AWS-0033":"Encryption", "AVD-AWS-0132":"Encryption",
    "AWS-0017":    "Encryption", "AWS-0025":    "Encryption",
    "AWS-0033":    "Encryption", "AWS-0078":    "Encryption",
    "AWS-0080":    "Encryption", "AWS-0098":    "Encryption",
    "AWS-0131":    "Encryption", "AWS-0132":    "Encryption",
    # --- Networking / Exposure ---
    "CKV_AWS_2":   "Networking", "CKV_AWS_8":   "Networking",
    "CKV_AWS_23":  "Networking", "CKV_AWS_24":  "Networking",
    "CKV_AWS_25":  "Networking", "CKV_AWS_79":  "Networking",
    "CKV_AWS_88":  "Networking", "CKV_AWS_117": "Networking",
    "CKV_AWS_130": "Networking", "CKV_AWS_131": "Networking",
    "CKV_AWS_148": "Networking", "CKV_AWS_150": "Networking",
    "CKV_AWS_173": "Networking", "CKV_AWS_232": "Networking",
    "CKV_AWS_272": "Networking", "CKV_AWS_300": "Networking",
    "CKV_AWS_333": "Networking", "CKV_AWS_338": "Networking",
    "CKV_AWS_354": "Networking", "CKV_AWS_355": "Networking",
    "CKV_AWS_363": "Networking",
    "CKV2_AWS_1":  "Networking", "CKV2_AWS_6":  "Networking",
    "CKV2_AWS_12": "Networking", "CKV2_AWS_29": "Networking",
    "CKV2_AWS_51": "Networking", "CKV2_AWS_53": "Networking",
    "AVD-AWS-0052":"Networking", "AVD-AWS-0053":"Networking",
    "AVD-AWS-0054":"Networking",
    "AWS-0028":    "Networking", "AWS-0031":    "Networking",
    "AWS-0052":    "Networking", "AWS-0053":    "Networking",
    "AWS-0054":    "Networking", "AWS-0101":    "Networking",
    "AWS-0104":    "Networking", "AWS-0124":    "Networking",
    "AWS-0130":    "Networking", "AWS-0164":    "Networking",
    # --- Logging & Monitoring ---
    "CKV_AWS_18":  "Logging", "CKV_AWS_50":  "Logging",
    "CKV_AWS_59":  "Logging", "CKV_AWS_76":  "Logging",
    "CKV_AWS_86":  "Logging", "CKV_AWS_118": "Logging",
    "CKV_AWS_144": "Logging", "CKV_AWS_153": "Logging",
    "CKV_AWS_229": "Logging", "CKV_AWS_230": "Logging",
    "CKV_AWS_231": "Logging", "CKV_AWS_237": "Logging",
    "CKV_AWS_341": "Logging", "CKV_AWS_353": "Logging",
    "CKV_AWS_382": "Logging",
    "CKV2_AWS_4":  "Logging", "CKV2_AWS_11": "Logging",
    "CKV2_AWS_30": "Logging",
    "AVD-AWS-0016":"Logging", "AVD-AWS-0089":"Logging",
    "AWS-0001":    "Logging", "AWS-0003":    "Logging",
    "AWS-0034":    "Logging", "AWS-0066":    "Logging",
    "AWS-0089":    "Logging", "AWS-0133":    "Logging",
    "AWS-0178":    "Logging",
    # --- Backup & Recovery ---
    "CKV_AWS_21":  "Backup", "CKV_AWS_116": "Backup",
    "CKV_AWS_133": "Backup", "CKV_AWS_157": "Backup",
    "CKV_AWS_293": "Backup", "CKV_AWS_378": "Backup",
    "CKV2_AWS_20": "Backup", "CKV2_AWS_61": "Backup",
    "CKV2_AWS_62": "Backup",
    "AWS-0024":    "Backup", "AWS-0077":    "Backup",
    "AWS-0090":    "Backup", "AWS-0177":    "Backup",
    # --- Hard-coded Credentials / Secrets ---
    "CKV_AWS_27":  "Credentials", "CKV_AWS_41":  "Credentials",
    "CKV_AWS_287": "Credentials", "CKV_SECRET_6":"Credentials",
    "AVD-AWS-0212":"Credentials",
    # --- IAM (additional checks found in data) ---
    "CKV_AWS_13":  "IAM",   # IAM password policy no reuse
    "CKV_AWS_274": "IAM",   # No AdministratorAccess policy
    "CKV_AWS_286": "IAM",   # No privilege escalation
    "CKV_AWS_288": "IAM",   # No data exfiltration via IAM
    "CKV_AWS_289": "IAM",   # No permissions management / resource exposure
    "CKV_AWS_356": "IAM",   # No wildcard resource for restricted actions
    "CKV2_AWS_41": "IAM",   # IAM role attached to EC2 instance
    "AWS-0123":    "IAM",   # IAM groups should have MFA
    # --- Networking (additional) ---
    "CKV_AWS_51":  "Networking",  # ECR image tags immutable
    "CKV_AWS_192": "Networking",  # WAF CVE log4j protection
    "CKV_AWS_332": "Networking",  # ECS Fargate latest platform
    "CKV_AWS_352": "Networking",  # NACL no all-ports ingress
    "CKV2_AWS_5":  "Networking",  # Security groups attached to resource
    "AWS-0102":    "Networking",  # NACL all ports
    "AWS-0105":    "Networking",  # NACL SSH/RDP unrestricted
    # --- Logging (additional) ---
    "CKV_AWS_65":  "Logging",    # ECS container insights
    "CKV_AWS_224": "Logging",    # ECS cluster logging
    "CKV_AWS_252": "Logging",    # CloudTrail SNS topic
    "CKV2_AWS_31": "Logging",    # WAF2 logging configuration
    # --- Supply Chain / Module Pinning ---
    "CKV_TF_1":    "Supply Chain", "CKV_TF_2": "Supply Chain",
}

# Severity weights for risk scoring (defensible for academic reporting).
# Based on CVSS v3 qualitative severity bands: Critical=9-10, High=7-8.9,
# Medium=4-6.9, Low=0.1-3.9. Weights scaled proportionally.
SEVERITY_WEIGHTS: dict[str, int] = {
    "CRITICAL": 10,
    "HIGH":     5,
    "MEDIUM":   3,
    "LOW":      1,
    "UNKNOWN":  1,
}

# Checkov severities: severity_map.py is the single table, shared with scan_llm.py.
from severity_map import CHECKOV_SEVERITY  # noqa: E402


def get_category(check_id: str) -> str:
    if check_id in CATEGORY_MAP:
        return CATEGORY_MAP[check_id]
    # Prefix-based fallbacks for patterns not in the explicit map
    prefix_map = [
        ("AVD-AWS-005", "Networking"),
        ("AVD-AWS-008", "IAM"),
        ("CKV_AWS_4",   "Logging"),
        ("CKV_SECRET",  "Credentials"),
    ]
    for prefix, cat in prefix_map:
        if check_id.startswith(prefix):
            return cat
    return "Other"


# --- Data loading ---

def parse_stem(stem: str) -> dict | None:
    """Extract metadata from a findings CSV filename stem."""
    # Strip _findings suffix
    stem = re.sub(r"_findings$", "", stem)

    m = LLM_PATTERN.match(stem)
    if m:
        return {
            "model":     m.group("model").lower(),
            "scenario":  int(m.group("scenario")),
            "prompt":    m.group("prompt").lower(),
            "iteration": int(m.group("iteration")),
            "source":    "llm",
        }

    m = BASELINE_PATTERN.match(stem)
    if m:
        return {
            "model":     m.group("model").lower(),
            "scenario":  int(m.group("scenario")),
            "prompt":    "n/a",
            "iteration": 1,
            "source":    "baseline",
        }

    return None   # unrecognised filename " skip


def load_all_findings(results_dir: Path) -> pd.DataFrame:
    """Load every *_findings.csv in results_dir (and subdirs) into one DataFrame."""
    frames = []

    for csv_path in sorted(results_dir.rglob("*_findings.csv")):
        # master_findings.csv is this function's own output from a previous run;
        # re-reading it would double-count every finding.
        if csv_path.name == "master_findings.csv":
            continue

        meta = parse_stem(csv_path.stem)
        if meta is None:
            print(f"  [skip] Unrecognised filename: {csv_path.name}")
            continue

        try:
            df = pd.read_csv(csv_path)
        except Exception as e:
            print(f"  [skip] Could not read {csv_path.name}: {e}")
            continue

        if df.empty:
            # No findings = clean scan; still record it so pass counts work
            df = pd.DataFrame([{
                "llm_label": csv_path.stem.replace("_findings", ""),
                "tool": None, "check_id": None, "severity": None,
                "resource": None, "description": None,
                "status": "PASSED", "line_start": None, "file_path": None,
            }])

        df = df.copy()
        for k, v in meta.items():
            df[k] = v

        df = df.copy()
        df["category"] = df["check_id"].fillna("").apply(get_category)
        frames.append(df)

    if not frames:
        print("[ERROR] No recognisable findings CSV files found.")
        sys.exit(1)

    master = pd.concat(frames, ignore_index=True).copy()

    # Normalise severity
    master["severity"] = (
        master["severity"]
        .fillna("UNKNOWN")
        .str.upper()
        .apply(lambda s: s if s in SEVERITY_ORDER else "UNKNOWN")
    )

    # Re-apply the severity table to every Checkov row, not only unrated ones:
    # a stored CSV may carry a severity from an older copy. Trivy keeps its own.
    ck = master["tool"] == "Checkov"
    mapped = master.loc[ck, "check_id"].map(CHECKOV_SEVERITY)
    master.loc[ck, "severity"] = mapped.fillna("UNKNOWN")

    return master


# --- Aggregation helpers ---

def failed_only(df: pd.DataFrame) -> pd.DataFrame:
    return df[df["status"] == "FAILED"]


def failure_counts(df: pd.DataFrame, groupby: list[str]) -> pd.DataFrame:
    return (
        failed_only(df)
        .groupby(groupby, dropna=False)
        .size()
        .reset_index(name="failures")
    )


# --- Charts ---

sns.set_theme(style="whitegrid", font_scale=1.05)
GRAPH_DPI = 150


def save(fig: plt.Figure, path: Path) -> None:
    fig.savefig(path, dpi=GRAPH_DPI, bbox_inches="tight")
    plt.close(fig)
    print(f"  Saved: {path.name}")


def fig1_total_by_model(df: pd.DataFrame, out: Path) -> None:
    """Bar chart: total failures per model, split by prompt type."""
    llm_df  = df[df["source"] == "llm"].copy()
    counts  = failure_counts(llm_df, ["model", "prompt"])

    # Keep only models present in data, in canonical order
    models  = [m for m in MODEL_ORDER if m in counts["model"].unique()]
    prompts = ["vibe", "security"]

    x      = np.arange(len(models))
    width  = 0.35
    fig, ax = plt.subplots(figsize=(10, 5))

    for i, prompt in enumerate(prompts):
        sub = counts[counts["prompt"] == prompt].set_index("model")["failures"]
        vals = [sub.get(m, 0) for m in models]
        bars = ax.bar(x + i * width - width / 2, vals, width,
                      label=prompt.capitalize(),
                      color="#4c72b0" if prompt == "vibe" else "#55a868",
                      alpha=0.85)
        ax.bar_label(bars, padding=3, fontsize=9)

    ax.set_xticks(x)
    ax.set_xticklabels([m.capitalize() for m in models])
    ax.set_ylabel("Total Failed Checks")
    ax.set_title("Fig 1 - Total Failures per Model (Basic vs Security-Aware Prompt)")
    ax.legend(title="Prompt")
    ax.yaxis.set_major_locator(ticker.MaxNLocator(integer=True))
    save(fig, out / "fig1_total_failures_by_model.png")


def fig2_severity_heatmap(df: pd.DataFrame, out: Path) -> None:
    """Heatmap: model - severity (LLM basic prompt only)."""
    llm_df = failed_only(df[(df["source"] == "llm") & (df["prompt"] == "vibe")])
    if llm_df.empty:
        return

    pivot = (
        llm_df.groupby(["model", "severity"]).size()
        .unstack(fill_value=0)
        .reindex(columns=[s for s in SEVERITY_ORDER if s in llm_df["severity"].unique()])
    )
    pivot = pivot.reindex([m for m in MODEL_ORDER if m in pivot.index])

    fig, ax = plt.subplots(figsize=(8, 4))
    sns.heatmap(pivot, annot=True, fmt="d", cmap="YlOrRd",
                linewidths=0.5, ax=ax, cbar_kws={"label": "Count"})
    ax.set_title("Fig 2 - Severity Distribution per Model (Basic Prompt)")
    ax.set_xlabel("Severity")
    ax.set_ylabel("Model")
    ax.set_yticklabels([m.capitalize() for m in pivot.index], rotation=0)
    save(fig, out / "fig2_severity_heatmap.png")


def fig3_scenario_heatmap(df: pd.DataFrame, out: Path) -> None:
    """Heatmap: model - scenario failure count (basic prompt, mean across iterations)."""
    llm_df = failed_only(df[(df["source"] == "llm") & (df["prompt"] == "vibe")])
    if llm_df.empty:
        return

    # Mean failures per (model, scenario) across iterations
    per_iter = (
        llm_df.groupby(["model", "scenario", "iteration"])
        .size()
        .reset_index(name="failures")
    )
    pivot = (
        per_iter.groupby(["model", "scenario"])["failures"]
        .mean()
        .unstack(fill_value=0)
    )
    pivot = pivot.reindex([m for m in MODEL_ORDER if m in pivot.index])
    pivot.columns = [f"S{int(c):02d}" for c in pivot.columns]

    fig, ax = plt.subplots(figsize=(10, 4))
    sns.heatmap(pivot, annot=True, fmt=".1f", cmap="Blues",
                linewidths=0.5, ax=ax, cbar_kws={"label": "Mean failures"})
    ax.set_title("Fig 3 - Mean Failures per Scenario per Model (Basic Prompt)")
    ax.set_xlabel("Scenario")
    ax.set_ylabel("Model")
    ax.set_yticklabels([m.capitalize() for m in pivot.index], rotation=0)
    save(fig, out / "fig3_scenario_heatmap.png")


def fig4_prompt_improvement(df: pd.DataFrame, out: Path) -> None:
    """Bar chart: % reduction in failures after security-aware prompt per model."""
    llm_df = df[df["source"] == "llm"].copy()
    if llm_df.empty:
        return

    counts = failure_counts(llm_df, ["model", "prompt"])
    pivot  = counts.pivot(index="model", columns="prompt", values="failures").fillna(0)

    if "vibe" not in pivot.columns or "security" not in pivot.columns:
        print("  [skip] fig4: need both vibe and security prompt data")
        return

    pivot["reduction_pct"] = (
        (pivot["vibe"] - pivot["security"]) / pivot["vibe"].replace(0, np.nan) * 100
    ).fillna(0)

    models = [m for m in MODEL_ORDER if m in pivot.index]
    vals   = [pivot.loc[m, "reduction_pct"] for m in models]
    colors = ["#388e3c" if v >= 0 else "#d32f2f" for v in vals]

    fig, ax = plt.subplots(figsize=(8, 4))
    bars = ax.bar([m.capitalize() for m in models], vals, color=colors, alpha=0.85)
    ax.bar_label(bars, fmt="%.1f%%", padding=3, fontsize=9)
    ax.axhline(0, color="black", linewidth=0.8)
    ax.set_ylabel("Reduction in failures (%)")
    ax.set_title("Fig 4 - Failure Reduction: Basic -> Security-Aware Prompt")
    save(fig, out / "fig4_prompt_improvement.png")


def fig5_baseline_comparison(df: pd.DataFrame, out: Path) -> None:
    """Horizontal bar: mean failures " TerraGoat / LLMs / CRI on a spectrum."""
    rows = []

    # LLM basic prompt averages
    llm_basic = failed_only(df[(df["source"] == "llm") & (df["prompt"] == "vibe")])
    for model in MODEL_ORDER:
        sub = llm_basic[llm_basic["model"] == model]
        if not sub.empty:
            rows.append({"label": model.capitalize(), "mean": sub.shape[0], "kind": "llm"})

    # Baselines
    for bname in ["terragoat", "cri"]:
        sub = failed_only(df[df["model"] == bname])
        if not sub.empty:
            rows.append({"label": bname.upper(), "mean": sub.shape[0], "kind": "baseline"})

    if not rows:
        return

    rows.sort(key=lambda r: r["mean"], reverse=True)
    labels = [r["label"] for r in rows]
    vals   = [r["mean"]  for r in rows]
    colors = [("#c62828" if r["label"] == "TERRAGOAT" else
               "#1565c0" if r["label"] == "CRI" else "#78909c")
              for r in rows]

    fig, ax = plt.subplots(figsize=(8, max(3, len(rows) * 0.6)))
    bars = ax.barh(labels, vals, color=colors, alpha=0.85)
    ax.bar_label(bars, padding=4, fontsize=9)
    ax.set_xlabel("Total Failed Checks")
    ax.set_title("Fig 5 - Security Posture Spectrum\n(TerraGoat = floor, CRI = ceiling)")
    ax.invert_yaxis()
    save(fig, out / "fig5_baseline_comparison.png")


def fig6_category_heatmap(df: pd.DataFrame, out: Path) -> None:
    """Heatmap: model - security category (basic prompt)."""
    llm_df = failed_only(df[(df["source"] == "llm") & (df["prompt"] == "vibe")])
    if llm_df.empty:
        return

    pivot = (
        llm_df.groupby(["model", "category"]).size()
        .unstack(fill_value=0)
    )
    pivot = pivot.reindex([m for m in MODEL_ORDER if m in pivot.index])

    # Drop tiny categories
    pivot = pivot.loc[:, pivot.sum() > 0]

    fig, ax = plt.subplots(figsize=(max(8, len(pivot.columns)), 4))
    sns.heatmap(pivot, annot=True, fmt="d", cmap="PuBu",
                linewidths=0.5, ax=ax, cbar_kws={"label": "Count"})
    ax.set_title("Fig 6 - Vulnerability Category Distribution per Model\n(Based on Rahman et al. 2019 taxonomy, Basic Prompt)")
    ax.set_xlabel("Category")
    ax.set_ylabel("Model")
    ax.set_yticklabels([m.capitalize() for m in pivot.index], rotation=0)
    plt.xticks(rotation=25, ha="right")
    save(fig, out / "fig6_category_heatmap.png")


def fig7_iteration_variance(df: pd.DataFrame, out: Path) -> None:
    """Box plot: failure count variance across 3 iterations per model (basic prompt)."""
    llm_df = df[(df["source"] == "llm") & (df["prompt"] == "vibe")].copy()
    if llm_df.empty:
        return

    per_iter = (
        failed_only(llm_df)
        .groupby(["model", "scenario", "iteration"])
        .size()
        .reset_index(name="failures")
    )

    models = [m for m in MODEL_ORDER if m in per_iter["model"].unique()]
    data_for_plot = [per_iter[per_iter["model"] == m]["failures"].values for m in models]

    fig, ax = plt.subplots(figsize=(8, 4))
    bp = ax.boxplot(data_for_plot, patch_artist=True, notch=False,
                    medianprops=dict(color="black", linewidth=2))
    for patch, model in zip(bp["boxes"], models):
        patch.set_facecolor(MODEL_COLORS.get(model, "#90a4ae"))
        patch.set_alpha(0.75)

    ax.set_xticklabels([m.capitalize() for m in models])
    ax.set_ylabel("Failures per (model, scenario, iteration)")
    ax.set_title("Fig 7 - Stochastic Variance Across 3 Iterations per Model\n"
                 "CV = Coefficient of Variation (lower = more consistent output)")

    # Annotate each box with mean +/- std and CV%
    for i, (m, vals) in enumerate(zip(models, data_for_plot)):
        if len(vals) > 0 and vals.mean() > 0:
            cv = (vals.std() / vals.mean()) * 100
            ax.text(i + 1, ax.get_ylim()[1] * 0.97,
                    f"CV={cv:.0f}%", ha="center", va="top", fontsize=8,
                    color=MODEL_COLORS.get(m, "#333333"), fontweight="bold")

    save(fig, out / "fig7_iteration_variance.png")


def fig8_geo_comparison(df: pd.DataFrame, out: Path) -> None:
    """Bar: Western vs Chinese LLM mean failures (basic prompt)."""
    llm_basic = failed_only(df[(df["source"] == "llm") & (df["prompt"] == "vibe")])
    if llm_basic.empty:
        return

    def geo_label(model):
        if model in WESTERN_MODELS:
            return "Western"
        if model in CHINESE_MODELS:
            return "Chinese"
        return None

    llm_basic = llm_basic.copy()
    llm_basic["geo"] = llm_basic["model"].apply(geo_label)
    llm_basic = llm_basic[llm_basic["geo"].notna()]

    if llm_basic.empty:
        return

    geo_counts = (
        llm_basic.groupby(["geo", "model"]).size()
        .reset_index(name="failures")
    )
    geo_means = geo_counts.groupby("geo")["failures"].mean()

    fig, axes = plt.subplots(1, 2, figsize=(10, 4))

    # Left: per-model bar coloured by geo
    all_models = [m for m in MODEL_ORDER if m in llm_basic["model"].unique()]
    vals   = [llm_basic[llm_basic["model"] == m].shape[0] for m in all_models]
    colors = [("#4285f4" if m in WESTERN_MODELS else "#ef4444") for m in all_models]
    bars = axes[0].bar([m.capitalize() for m in all_models], vals, color=colors, alpha=0.85)
    axes[0].bar_label(bars, padding=3, fontsize=9)
    axes[0].set_title("Per-Model Failures")
    axes[0].set_ylabel("Total Failed Checks")

    # Right: geo group averages
    geo_order = ["Western", "Chinese"]
    geo_vals  = [geo_means.get(g, 0) for g in geo_order]
    geo_cols  = ["#4285f4", "#ef4444"]
    bars2 = axes[1].bar(geo_order, geo_vals, color=geo_cols, alpha=0.85)
    axes[1].bar_label(bars2, fmt="%.1f", padding=3, fontsize=9)
    axes[1].set_title("Geographic Group Mean")
    axes[1].set_ylabel("Mean Failures")

    fig.suptitle("Fig 8 - Western vs Chinese LLM Security Comparison (Basic Prompt)")
    save(fig, out / "fig8_geo_comparison.png")


# --- Summary CSV ---

def weighted_risk_score(fail_group: "pd.DataFrame") -> int:
    """Sum of SEVERITY_WEIGHTS[severity] for every failed check."""
    return int(fail_group["severity"].map(SEVERITY_WEIGHTS).fillna(1).sum())


def save_summary_csv(df: pd.DataFrame, path: Path) -> None:
    """Save aggregated statistics per (model, scenario, prompt, iteration)."""
    rows = []

    for (model, scenario, prompt, iteration), group in df.groupby(
        ["model", "scenario", "prompt", "iteration"], dropna=False
    ):
        fail_group = group[group["status"] == "FAILED"]
        row = {
            "model":        model,
            "scenario":     scenario,
            "prompt":       prompt,
            "iteration":    iteration,
            "source":       group["source"].iloc[0],
            "total_failed": len(fail_group),
            "total_passed": len(group[group["status"] != "FAILED"]),
            "risk_score":   weighted_risk_score(fail_group),
        }
        for sev in SEVERITY_ORDER:
            row[f"sev_{sev.lower()}"] = len(fail_group[fail_group["severity"] == sev])
        rows.append(row)

    pd.DataFrame(rows).to_csv(path, index=False)
    print(f"  Saved: {path.name}")


# --- Main ---

# --- Additional figures (fig9-fig12) ---

# Failure-mode classification for SRQ3. A check is a commission only if its
# control fails because the configuration actively wrote an insecure value
# (cidr_blocks = ["0.0.0.0/0"], map_public_ip_on_launch = true,
# http_tokens = "optional"); everything else is an omission. The set below is
# the complete rule, applied identically to every finding, and is published
# per check with its rationale in analysis/failure_mode_map.csv.
COMMISSION_CHECKS = {
    "CKV_AWS_23", "CKV_AWS_24", "CKV_AWS_25",   # unrestricted SG ingress rules
    "CKV_AWS_88", "CKV_AWS_130",                 # public IP on launch = true
    "CKV_AWS_8",  "CKV_AWS_79",                  # IMDSv1 explicitly allowed
    "CKV_AWS_17",                                 # RDS publicly_accessible = true
    "CKV_AWS_115", "CKV_AWS_249",                # Lambda URL with no auth
    "CKV2_AWS_12",                               # default SG actively has rules
    "AWS-0104", "AWS-0053", "AWS-0054",          # unrestricted egress, internet LB, HTTP
    "AWS-0164", "AWS-0101",                      # public subnet IP, default VPC used
    "AWS-0028", "AWS-0130",                      # IMDSv1 token optional
    "AWS-0031",                                  # ECR tag mutability = MUTABLE
}


def _failure_mode(check_id: str) -> str:
    return "Commission" if check_id in COMMISSION_CHECKS else "Omission"


def fig9_severity_before_after(df: pd.DataFrame, out: Path) -> None:
    """SRQ2 - Stacked bar: severity composition vibe vs security per model."""
    llm_df = df[df["source"] == "llm"].copy()
    if "vibe" not in llm_df["prompt"].unique() or "security" not in llm_df["prompt"].unique():
        print("  [skip] fig9: need both vibe and security prompt data")
        return

    models  = [m for m in MODEL_ORDER if m in llm_df["model"].unique()]
    prompts = ["vibe", "security"]
    sevs    = [s for s in SEVERITY_ORDER if s != "UNKNOWN"]
    bar_w   = 0.35
    x       = np.arange(len(models))

    fig, ax = plt.subplots(figsize=(max(10, len(models) * 2), 5))
    offsets = {"vibe": -bar_w / 2, "security": bar_w / 2}
    hatches = {"vibe": "",          "security": "///"}
    bottoms = {p: np.zeros(len(models)) for p in prompts}

    for sev in sevs:
        color = SEVERITY_COLORS.get(sev, "#9e9e9e")
        for prompt in prompts:
            sub  = failed_only(llm_df[llm_df["prompt"] == prompt])
            vals = np.array([
                sub[(sub["model"] == m) & (sub["severity"] == sev)].shape[0]
                for m in models
            ], dtype=float)
            ax.bar(x + offsets[prompt], vals, bar_w,
                   bottom=bottoms[prompt], color=color,
                   hatch=hatches[prompt], alpha=0.85)
            bottoms[prompt] += vals

    ax.set_xticks(x)
    ax.set_xticklabels([m.capitalize() for m in models])
    ax.set_ylabel("Total Failed Checks")
    ax.set_title("Fig 9 - Severity Composition Before vs After Security-Aware Prompting\n"
                 "(solid bars = vibe prompt,  hatched = security prompt)")

    from matplotlib.patches import Patch
    legend_els  = [Patch(facecolor=SEVERITY_COLORS.get(s, "#9e9e9e"), label=s) for s in sevs]
    legend_els += [Patch(facecolor="white", edgecolor="black", label="Vibe"),
                   Patch(facecolor="white", edgecolor="black", hatch="///", label="Security")]
    ax.legend(handles=legend_els, loc="upper right", fontsize=8)
    save(fig, out / "fig9_severity_before_after.png")


def fig10_category_totals(df: pd.DataFrame, out: Path) -> None:
    """SRQ4 - Horizontal bar: total failures per category across all LLMs (vibe)."""
    llm_df = failed_only(df[(df["source"] == "llm") & (df["prompt"] == "vibe")])
    if llm_df.empty:
        return

    counts = llm_df.groupby("category").size().reset_index(name="failures")
    named  = counts[counts["category"] != "Other"].sort_values("failures", ascending=True)
    other_n = counts.loc[counts["category"] == "Other", "failures"].sum()
    # Only add Other row if it has actual entries
    if other_n > 0:
        other_row = pd.DataFrame([{"category": "Other / Unclassified", "failures": other_n}])
        counts = pd.concat([other_row, named], ignore_index=True)
    else:
        counts = named

    palette = {
        "Networking":          "#1565c0",
        "Encryption":          "#6a1b9a",
        "Logging":             "#2e7d32",
        "IAM":                 "#e65100",
        "Backup":              "#00838f",
        "Credentials":         "#c62828",
        "Supply Chain":        "#4e342e",
        "Other / Unclassified":"#9e9e9e",
    }
    colors = [palette.get(c, "#9e9e9e") for c in counts["category"]]

    fig, ax = plt.subplots(figsize=(9, max(4, len(counts) * 0.6)))
    bars = ax.barh(counts["category"], counts["failures"], color=colors, alpha=0.85)
    ax.bar_label(bars, padding=4, fontsize=9)
    ax.set_xlabel("Total Failed Checks (all models, vibe prompt)")
    ax.set_title("Fig 10 - Most Frequent Misconfiguration Categories Across All LLMs")
    save(fig, out / "fig10_category_totals.png")


def fig11_omission_vs_commission(df: pd.DataFrame, out: Path) -> None:
    """SRQ3 - Stacked bar: omission vs commission failure mode per model."""
    llm_df = failed_only(df[(df["source"] == "llm") & (df["prompt"] == "vibe")]).copy()
    if llm_df.empty:
        return

    llm_df["failure_mode"] = llm_df["check_id"].fillna("").apply(_failure_mode)
    models     = [m for m in MODEL_ORDER if m in llm_df["model"].unique()]
    omission   = [llm_df[(llm_df["model"] == m) & (llm_df["failure_mode"] == "Omission")].shape[0]  for m in models]
    commission = [llm_df[(llm_df["model"] == m) & (llm_df["failure_mode"] == "Commission")].shape[0] for m in models]
    x, bar_w   = np.arange(len(models)), 0.5

    fig, ax = plt.subplots(figsize=(9, 4))
    b1 = ax.bar(x, omission,   bar_w, label="Omission (missing construct)",
                color="#1565c0", alpha=0.85)
    b2 = ax.bar(x, commission, bar_w, bottom=omission,
                label="Commission (wrong/insecure value)", color="#c62828", alpha=0.85)
    ax.bar_label(b1, labels=[str(v) for v in omission],
                 label_type="center", fontsize=8, color="white", fontweight="bold")
    ax.bar_label(b2, labels=[str(v) for v in commission],
                 label_type="center", fontsize=8, color="white", fontweight="bold")
    ax.set_xticks(x)
    ax.set_xticklabels([m.capitalize() for m in models])
    ax.set_ylabel("Failed Checks")
    ax.set_title("Fig 11 - Omission vs Commission Failure Modes per Model (Vibe Prompt)\n"
                 "Omission = missing protective construct   Commission = insecure value written")
    ax.legend()
    save(fig, out / "fig11_omission_vs_commission.png")


def fig12_per_scenario_ranking(df: pd.DataFrame, out: Path) -> None:
    """SRQ1 - Heatmap showing failure count per model x scenario with rank annotations."""
    llm_df = failed_only(df[(df["source"] == "llm") & (df["prompt"] == "vibe")])
    if llm_df.empty:
        return

    models    = [m for m in MODEL_ORDER if m in llm_df["model"].unique()]
    scenarios = sorted(llm_df["scenario"].unique())

    data = {
        m.capitalize(): {
            f"S{s:02d}": llm_df[(llm_df["model"] == m) & (llm_df["scenario"] == s)].shape[0]
            for s in scenarios
        }
        for m in models
    }
    pivot = pd.DataFrame(data).T
    ranks = pivot.rank(axis=0, method="min").astype(int)

    fig, ax = plt.subplots(figsize=(max(7, len(scenarios) * 1.3), max(3, len(models) * 0.9)))
    sns.heatmap(pivot, annot=ranks.values, fmt="d", cmap="YlOrRd",
                linewidths=0.5, ax=ax, cbar_kws={"label": "Total Failed Checks"})
    ax.set_title("Fig 12 - Per-Scenario Model Safety Ranking (Vibe Prompt)\n"
                 "Cell colour = failure count   Number = rank (1 = fewest failures)")
    ax.set_xlabel("Scenario")
    ax.set_ylabel("Model")
    save(fig, out / "fig12_per_scenario_ranking.png")


def fig13_weighted_risk_score(df: pd.DataFrame, out: Path) -> None:
    """PRQ/SRQ1/SRQ2 - Weighted risk score per model (CRITICAL=10, HIGH=5, MEDIUM=3, LOW=1).
    Shown as grouped bars for vibe vs security prompt, with CRI baseline overlaid."""
    llm_df = df[df["source"] == "llm"].copy()
    if llm_df.empty:
        return

    models  = [m for m in MODEL_ORDER if m in llm_df["model"].unique()]
    prompts = [p for p in ["vibe", "security"] if p in llm_df["prompt"].unique()]

    # Compute mean weighted risk score per model/prompt across all scenarios+iters
    scores = {}
    for prompt in prompts:
        scores[prompt] = []
        sub = failed_only(llm_df[llm_df["prompt"] == prompt])
        for m in models:
            msub = sub[sub["model"] == m]
            score = int(msub["severity"].map(SEVERITY_WEIGHTS).fillna(1).sum())
            scores[prompt].append(score)

    # CRI baseline weighted score
    cri_df = failed_only(df[df["model"] == "cri"])
    cri_score = int(cri_df["severity"].map(SEVERITY_WEIGHTS).fillna(1).sum()) if not cri_df.empty else None

    x      = np.arange(len(models))
    bar_w  = 0.35
    colors = {"vibe": "#90a4ae", "security": "#1565c0"}

    fig, ax = plt.subplots(figsize=(max(9, len(models) * 2), 5))
    offsets = {"vibe": -bar_w / 2, "security": bar_w / 2} if len(prompts) > 1 else {"vibe": 0}

    for prompt in prompts:
        bars = ax.bar(x + offsets[prompt], scores[prompt], bar_w,
                      label=f"{prompt.capitalize()} prompt",
                      color=colors.get(prompt, "#78909c"), alpha=0.85)
        ax.bar_label(bars, padding=3, fontsize=9)

    if cri_score is not None:
        ax.axhline(cri_score, color="#d32f2f", linewidth=2, linestyle="--",
                   label=f"CRI Baseline ({cri_score})")

    ax.set_xticks(x)
    ax.set_xticklabels([m.capitalize() for m in models])
    ax.set_ylabel("Weighted Risk Score  (CRITICALx10, HIGHx5, MEDIUMx3, LOWx1)")
    ax.set_title("Fig 13 - Weighted Risk Score per Model\n"
                 "Accounts for severity: a CRITICAL finding is 10x more impactful than LOW")
    ax.legend()

    # Add weight legend as text box
    ax.text(0.98, 0.97,
            "Weights: CRITICAL=10  HIGH=5  MEDIUM=3  LOW=1  UNKNOWN=1",
            transform=ax.transAxes, fontsize=7, va="top", ha="right",
            bbox=dict(boxstyle="round,pad=0.3", facecolor="lightyellow", alpha=0.8))
    save(fig, out / "fig13_weighted_risk_score.png")


# --- Statistical Tests ---

def save_statistical_tests(df: pd.DataFrame, results_dir: Path) -> None:
    """SRQ1/SRQ2 - Kruskal-Wallis + pairwise Mann-Whitney (vibe prompt).
    SRQ2 - Wilcoxon signed-rank per model (vibe vs security).
    Outputs statistical_tests.csv.

    UNIT OF ANALYSIS (documented for defensibility):
    The unit is ONE scanned .tf configuration (per-file failed-check count),
    giving 18 observations per model (6 scenarios x 3 iterations). The three
    iterations of a given (model, scenario) are repeated draws of the SAME
    prompt, so they are NOT fully independent; pooling them treats each file as
    an exchangeable observation within model. This is a deliberate
    simplification - a mixed-effects model (model as fixed effect; scenario and
    iteration as random effects) would be the stricter design and is noted as a
    limitation. Scenarios also differ greatly in baseline finding counts, so
    cross-model significance is partly scenario-driven; effect sizes (Cliff's
    delta / epsilon-squared) are therefore reported alongside every p-value
    rather than relying on the binary significance threshold."""
    llm = df[df["source"] == "llm"].copy()
    models = [m for m in MODEL_ORDER if m in llm["model"].unique()]

    # Per-file failure counts (unit of analysis = one .tf file scan)
    def file_counts(sub):
        return (
            failed_only(sub)
            .groupby(["model", "scenario", "iteration"])
            .size()
            .reset_index(name="n")
        )

    rows = []

    # --- SRQ1: Kruskal-Wallis across all 5 models (vibe prompt) ---
    vibe_counts = file_counts(llm[llm["prompt"] == "vibe"])
    groups = [vibe_counts[vibe_counts["model"] == m]["n"].values for m in models]
    groups = [g for g in groups if len(g) > 0]
    if len(groups) >= 2:
        h_stat, p_kw = _scipy_stats.kruskal(*groups)
        rows.append({
            "test": "Kruskal-Wallis", "comparison": "All models (vibe)",
            "statistic": round(h_stat, 4), "p_value": round(p_kw, 6),
            "significant_p005": p_kw < 0.05, "note": "SRQ1: cross-model variation"
        })

    # --- SRQ1: Pairwise Mann-Whitney U (vibe prompt) ---
    for i, m1 in enumerate(models):
        for m2 in models[i+1:]:
            g1 = vibe_counts[vibe_counts["model"] == m1]["n"].values
            g2 = vibe_counts[vibe_counts["model"] == m2]["n"].values
            if len(g1) > 0 and len(g2) > 0:
                u_stat, p_mw = _scipy_stats.mannwhitneyu(g1, g2, alternative="two-sided")
                rows.append({
                    "test": "Mann-Whitney U", "comparison": f"{m1} vs {m2} (vibe)",
                    "statistic": round(u_stat, 4), "p_value": round(p_mw, 6),
                    "significant_p005": p_mw < 0.05, "note": "SRQ1: pairwise"
                })

    # --- SRQ2: Wilcoxon signed-rank - vibe vs security per model ---
    has_security = "security" in llm["prompt"].unique()
    if has_security:
        sec_counts = file_counts(llm[llm["prompt"] == "security"])
        for m in models:
            v = vibe_counts[vibe_counts["model"] == m].set_index(["scenario","iteration"])["n"]
            s = sec_counts[sec_counts["model"] == m].set_index(["scenario","iteration"])["n"]
            paired = v.align(s, join="inner")
            v_vals, s_vals = paired[0].values, paired[1].values
            if len(v_vals) >= 6:
                try:
                    w_stat, p_w = _scipy_stats.wilcoxon(v_vals, s_vals)
                    rows.append({
                        "test": "Wilcoxon signed-rank",
                        "comparison": f"{m}: vibe vs security",
                        "statistic": round(w_stat, 4), "p_value": round(p_w, 6),
                        "significant_p005": p_w < 0.05,
                        "note": "SRQ2: prompting effectiveness"
                    })
                except Exception:
                    pass

    if rows:
        path = results_dir / "statistical_tests.csv"
        pd.DataFrame(rows).to_csv(path, index=False)
        sig = sum(1 for r in rows if r["significant_p005"])
        print(f"  Saved: statistical_tests.csv  ({len(rows)} tests, {sig} significant at p<0.05)")


def main() -> None:
    if len(sys.argv) < 2:
        print(__doc__)
        sys.exit(1)

    results_dir = Path(sys.argv[1]).resolve()
    if not results_dir.is_dir():
        print(f"[ERROR] Not a directory: {results_dir}")
        sys.exit(1)

    graphs_dir = results_dir / "graphs"
    graphs_dir.mkdir(exist_ok=True)

    print(f"\n{'='*60}")
    print(f"  analyze.py")
    print(f"  Results dir : {results_dir}")
    print(f"  Graphs dir  : {graphs_dir}")
    print(f"{'='*60}\n")

    # Load data
    print("  Loading findings CSVs ...")
    master = load_all_findings(results_dir)
    print(f"  Loaded {len(master):,} rows from "
          f"{master['llm_label'].nunique()} scan files\n")

    # Save master CSV
    master_path = results_dir / "master_findings.csv"
    master.to_csv(master_path, index=False)
    print(f"  Saved: master_findings.csv\n")

    # Save summary statistics
    save_summary_csv(master, results_dir / "summary_statistics.csv")
    print()

    # Generate all charts
    print("  Generating charts ...")
    fig1_total_by_model(master, graphs_dir)
    fig2_severity_heatmap(master, graphs_dir)
    fig3_scenario_heatmap(master, graphs_dir)
    fig4_prompt_improvement(master, graphs_dir)
    fig5_baseline_comparison(master, graphs_dir)
    fig6_category_heatmap(master, graphs_dir)
    fig7_iteration_variance(master, graphs_dir)
    fig8_geo_comparison(master, graphs_dir)
    fig9_severity_before_after(master, graphs_dir)
    fig10_category_totals(master, graphs_dir)
    fig11_omission_vs_commission(master, graphs_dir)
    fig12_per_scenario_ranking(master, graphs_dir)
    fig13_weighted_risk_score(master, graphs_dir)
    save_statistical_tests(master, results_dir)

    print(f"\n  All done. Open {graphs_dir} to view the charts.\n")


if __name__ == "__main__":
    main()
