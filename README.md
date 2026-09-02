# AI-Assisted Coding in IaC

Data, code and scan results for the MSc thesis *AI-Assisted Coding in IaC:
Evaluating Security Misconfigurations in LLM-Generated Terraform vs.
Human-Written Baselines* (Polish-Japanese Academy of Information Technology,
September 2026).

Five LLMs (ChatGPT, Claude, Gemini, DeepSeek and Qwen) were asked to write
Terraform for six AWS scenarios under two prompt conditions, three times each.
All 180 configurations were scanned with Checkov and Trivy and compared against
two human-written baselines: TerraGoat as a deliberately vulnerable floor, and a
Curated Reference Implementation (CRI) built for this study as a production-grade
ceiling.

Headline result, normalised to failed checks per resource block after
reconciling the two scanners:

| | Failed checks per resource |
|---|---|
| CRI (ceiling) | 0.00 |
| LLM output | 1.12 (range 0.71–1.40) |
| TerraGoat (floor) | 4.39 |

Nothing here deploys infrastructure or needs an AWS account. Both scanners read
`.tf` files locally.

## Quick start

```bash
python -m venv .venv
.venv/Scripts/activate          # Linux/macOS: source .venv/bin/activate
pip install -r requirements.txt

python analyze.py llm_outputs   # combine all scans, write the dataset
python reanalyze.py             # de-duplicate, normalise, Figure 5
python regen_dedup.py           # Figures 1-4 and 6-13
python analysis/run_stats.py    # inferential tests
```

Scan output is committed, so the analysis reproduces without rescanning. Run the
steps in that order: the last three all read `llm_outputs/master_findings.csv`,
which `analyze.py` writes.

Trivy is a standalone binary and is not on PyPI. Install it from
[its releases page](https://github.com/aquasecurity/trivy/releases); `scan_llm.py`
looks on `PATH` first, then in the VS Code Trivy extension directory. Terraform
is needed only for `terraform validate`.

## Repository layout

| Path | Contents |
|---|---|
| `llm_outputs/<model>/` | 36 generated configurations per model, plus `results/` with one findings CSV per file |
| `llm_outputs/cri/results/`, `llm_outputs/terragoat/results/` | baseline scan output |
| `llm_outputs/master_findings.csv` | every finding, one row each, with parsed metadata |
| `llm_outputs/summary_statistics.csv` | one row per scanned file (187 rows) |
| `llm_outputs/statistical_tests.csv` | the tests reported in Section 3.16 |
| `figures/` | all thirteen figures as published |
| `analysis/` | derived tables, the inferential tests and their write-up |
| `baseline_cri/` | the CRI: six scenarios, an integrating `stack/`, architecture notes and the Figure 2.1 diagram |
| `terragoat/aws/` | the AWS slice of Bridgecrew's TerraGoat, vendored unchanged |
| `prompts/prompts.json` | the twelve elicitation prompts, verbatim (Appendix A) |
| `REPRODUCIBILITY.md` | scanner invocations, tool versions, module pinning |

Scripts, in pipeline order:

| Script | Role |
|---|---|
| `scan_llm.py` | run Checkov and Trivy over one file or directory |
| `batch_scan.py` | run `scan_llm.py` across a directory |
| `scan_cri.py` | module-resolving Checkov scan of the CRI |
| `severity_map.py` | Checkov check to severity table |
| `analyze.py` | combine all findings, write the dataset and raw figures |
| `reanalyze.py` | de-duplication, density normalisation, severity sensitivity |
| `regen_dedup.py` | redraw the figures on the de-duplicated data |
| `analysis/run_stats.py` | hypothesis tests |

## Filename convention

Every file encodes its experimental cell, so no manifest is needed:

```
chatgpt_s01_vibe_iter1.tf       model _ scenario _ condition _ iteration
claude_s03_security_iter2.tf
```

`analyze.py` parses this to recover model, scenario, prompt type and iteration.
Baselines use `cri_s<NN>` and `terragoat_s<NN>`.

## Where each result comes from

| Thesis | Artefact |
|---|---|
| Figures 1-4, 6-13 | `figures/` (`regen_dedup.py`) |
| Figure 5, density spectrum | `figures/fig5_density_spectrum.png` (`reanalyze.py`) |
| Figure 2.1, CRI architecture | `baseline_cri/architecture_diagram.drawio` |
| 2,912 raw findings, 2,333 distinct | `analysis/dedup_reconciliation.csv` |
| Per-resource density (§2.6.3) | `analysis/density_per_model.csv` |
| Severity sensitivity (§2.12.3) | `analysis/severity_sensitivity.csv` |
| Omission vs commission (§3.13) | `analysis/failure_mode_map.csv` |
| Hypothesis tests (§3.16) | `llm_outputs/statistical_tests.csv`, extended in `analysis/statistical_results.md` |
| Appendix A prompts | `prompts/prompts.json` |

The generated `.tf` files were collected by hand through each provider's web
interface, following the protocol in Section 2.5. `prompts/prompts.json` holds
the exact prompt text used for each scenario and condition.

`figures/` holds one version of each figure: the thirteen the thesis prints.
`analyze.py` additionally writes `llm_outputs/graphs/` on the raw,
pre-deduplication counts, and `scan_llm.py` writes a readable `_summary.txt`
beside each findings CSV. Both are working output, regenerated on every run and
duplicating data that is already tracked, so neither is committed.

## Notes on the results

Three places where the code makes a call the thesis has no room to explain. None
of them changes a reported conclusion.

### The CRI is scanned two ways

The CRI is the only artefact built from registry modules, so it is the only one
where Checkov's `--download-external-modules` flag makes any difference. The
thesis reports the uniform pipeline: the same `scan_llm.py` call applied to all
187 artefacts. Under that call the CRI returns 20 findings, all of them the
`CKV_TF_1` module-pinning warning, and no AWS resource-level failures.

`scan_cri.py` resolves the module interiors instead and returns 56. That is the
fuller picture of the CRI as deployable code, but it cannot be set against the
LLM figures, because no generated configuration has a module interior to look
into. Both invocations are written up in
[REPRODUCIBILITY.md](REPRODUCIBILITY.md). The thesis records the consequence as
a limitation in Sections 3.7 and 3.19.

### One severity rating is a close call

Checkov's open-source edition returns no severity over JSON, so
`severity_map.py` assigns every Checkov severity used in the study.
`CKV_AWS_65` (ECS container insights) is rated HIGH here, read as an unmonitored
container platform. Read narrowly as an observability control it would sit with
the MEDIUM logging checks instead. Rating it MEDIUM moves 7 findings and changes
two cells of Figure 2; no total, ranking or test result depends on it.
Section 2.12.3 reports the broader sensitivity analysis, which recomputes the
weighted risk score under Checkov-only, Trivy-only and reconciled severities and
finds the model ranking stable.

### The statistics are extended, not replaced

Section 3.16 reports the sixteen tests `analyze.py` writes. That routine builds
its input with `groupby(...).size()`, which drops the five configurations that
produced zero findings and, through the join, their Wilcoxon partners.
[analysis/statistical_results.md](analysis/statistical_results.md) re-runs the
tests with all n = 18 files per cell kept, and adds the LLM-versus-CRI
comparisons the thesis does not run. Those additions establish H1
inferentially, where the thesis could only argue it descriptively.

## Baselines

`terragoat/aws` is the AWS portion of
[TerraGoat](https://github.com/bridgecrewio/terragoat), vendored unchanged. Only
the AWS slice is scanned, so no Azure, GCP or Alibaba findings enter the floor.
It contains no `module` blocks.

`baseline_cri/` was written for this study. Each resource block carries a
provenance comment naming the registry module, version and source file it came
from; every module is pinned to an exact version, with the resolved commit
hashes listed in `REPRODUCIBILITY.md`. All six scenarios and `stack/` pass
`terraform validate`.

## Licence

`terragoat/` is third-party code under its original Apache 2.0 licence
(Bridgecrew / Palo Alto Networks). The Terraform under `llm_outputs/` is model
output, reproduced as returned. It contains insecure configurations by design:
it is research data, not deployable infrastructure. The scanning and analysis
code and the CRI are the author's own work.
