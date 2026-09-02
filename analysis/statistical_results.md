# Supplementary inferential analysis

Thesis Section 3.16 reports the sixteen tests `analyze.py` writes to
`llm_outputs/statistical_tests.csv`. What follows re-runs those tests on the
complete per-file dataset and adds the LLM-versus-CRI comparisons the thesis
does not run. Every number below comes out of `python analysis/run_stats.py`.

Two differences from the thesis CSV:

- Zero-finding files are retained. `analyze.py` derives its test input with
  `groupby(...).size()` over the findings table, which drops the five
  configurations that produced no findings (ChatGPT s03/security/it2,
  Claude s04/vibe/it3, Qwen s01/security/it1, Qwen s05/vibe/it1 and it2) and,
  through the inner join, their Wilcoxon partners as well. A clean scan is a
  real observation, so this analysis works from `summary_statistics.csv`
  instead and keeps all n = 18 files per model per condition. The omnibus
  statistic changes accordingly: H = 2.3822 here against 1.4765 in the CSV.
- The CRI is included. Thesis Section 2.13 states that no inferential test
  was run against the CRI. Those tests are added here, and they are the
  strongest result in the dataset.

## Design

Unit of analysis: one scanned `.tf` configuration, measured as its number of
FAILED checks. 5 models x 6 scenarios x 3 iterations x 2 prompt conditions =
180 LLM files (n = 18 per model per condition); CRI n = 6, TerraGoat n = 1.

Counts are **raw**, before cross-tool de-duplication. The de-duplicated basis
used for the descriptive figures in Chapter 3 is computed separately by
`reanalyze.py`. De-duplication removes a near-constant fraction per file and so
does not change the rank-based tests below.

Software: Python 3.14, SciPy `stats`, `scikit-posthocs` 0.14.0 (`posthoc_dunn`).
Holm-Bonferroni is applied within each test family (Dunn: 10; Wilcoxon: 5;
LLM-vs-CRI: 5 per outcome). The omnibus and the two pooled tests stand alone
and are uncorrected.

## Results

| Test | Comparison | Statistic | p | p (Holm) | Effect size |
|---|---|---|---|---|---|
| Kruskal-Wallis | 5 models, vibe (N = 90) | H = 2.3822, df = 4 | 0.6659 | — | eps² ≈ 0 |
| Dunn | all 10 model pairs | — | 0.2941–0.9974 | 1.0000 | δ −0.216 to +0.201 |
| Wilcoxon | ChatGPT vibe vs security | W = 42.5 | 0.0606 | 0.0778 | r_rb = 0.503 |
| Wilcoxon | Claude vibe vs security | W = 37.5 | 0.0364 | 0.0778 | r_rb = 0.561 |
| Wilcoxon | Gemini vibe vs security | W = 7.0 | 0.0010 | **0.0050** | r_rb = 0.908 |
| Wilcoxon | DeepSeek vibe vs security | W = 16.0 | 0.0071 | **0.0283** | r_rb = 0.765 |
| Wilcoxon | Qwen vibe vs security | W = 29.5 | 0.0259 | 0.0778 | r_rb = 0.614 |
| Mann-Whitney | ChatGPT vibe vs CRI | U = 100.0 | 0.0024 | **0.0071** | δ = 0.852 |
| Mann-Whitney | Claude vibe vs CRI | U = 90.0 | 0.0172 | **0.0343** | δ = 0.667 |
| Mann-Whitney | Gemini vibe vs CRI | U = 102.0 | 0.0015 | **0.0059** | δ = 0.889 |
| Mann-Whitney | DeepSeek vibe vs CRI | U = 103.0 | 0.0012 | **0.0059** | δ = 0.907 |
| Mann-Whitney | Qwen vibe vs CRI | U = 90.0 | 0.0177 | **0.0343** | δ = 0.667 |
| Mann-Whitney | pooled LLM vs CRI (90 vs 6) | U = 485.0 | **0.0011** | — | δ = 0.796 |
| Mann-Whitney | ChatGPT vs CRI, CRITICAL+HIGH | U = 102.0 | 0.0012 | **0.0037** | δ = 0.889 |
| Mann-Whitney | Claude vs CRI, CRITICAL+HIGH | U = 96.0 | 0.0040 | **0.0046** | δ = 0.778 |
| Mann-Whitney | Gemini vs CRI, CRITICAL+HIGH | U = 108.0 | 0.0003 | **0.0015** | δ = 1.000 |
| Mann-Whitney | DeepSeek vs CRI, CRITICAL+HIGH | U = 105.0 | 0.0006 | **0.0025** | δ = 0.944 |
| Mann-Whitney | Qwen vs CRI, CRITICAL+HIGH | U = 99.0 | 0.0023 | **0.0046** | δ = 0.833 |
| Mann-Whitney | pooled LLM vs CRI, CRITICAL+HIGH | U = 510.0 | **0.0003** | — | δ = 0.889 |
| Mann-Whitney | Chinese (n = 36) vs Western (n = 54), vibe | U = 995.5 | 0.8493 | — | δ = 0.024, CI [−0.215, 0.260] |

Bold marks results significant after correction. eps² = epsilon-squared;
δ = Cliff's delta (0.147 / 0.33 / 0.474 for small / medium / large);
r_rb = matched-pairs rank-biserial correlation. Wilcoxon uses SciPy's default
`zero_method="wilcox"`, so tied pairs leave the rank sum: non-zero pairs are 17
for Gemini and Qwen, 16 for DeepSeek, 18 for the rest.

## What the tests show

### Cross-model comparisons

Nothing separates the five models. The omnibus is null (p = 0.6659) and all ten
Dunn comparisons come back at an adjusted p of 1.0000. The dispersion is why:
per-file standard deviations run 12.9 to 19.1 against means of 17 to 22, so
variance between scenarios swamps variance between models. At n = 18 per model
only a very large cross-model effect would have shown up here.

That is a null result and not a demonstration of equivalence. It fits the
descriptive framing Sections 3.14 and 3.16 already use for SRQ1: Gemini's mean
of 21.6 against Claude's 17.1 is a real ordering in the data, but it does not
separate from sampling noise.

### LLM output against the CRI

All ten LLM-vs-CRI comparisons survive correction, with large effects
throughout. Pooled on CRITICAL and HIGH findings, U = 510.0, p = 0.0003,
Cliff's delta 0.889. The CRI produced no CRITICAL and no HIGH finding in any of
the six scenarios, against an LLM mean of 9.22 per file. Gemini's delta is
1.000, meaning every Gemini file was worse than every CRI file.

### Security-aware prompting

Aggregate failures drop 44.5%, from 1,712 to 950, and the direction is the same
for all five models. Only Gemini and DeepSeek survive Holm correction, though.
Claude (p = 0.0364) and Qwen (p = 0.0259) are nominally significant and fail
after adjustment, and ChatGPT does not reach significance at all (p = 0.0606).

### Geographic cohorts

Medians are identical at 14.5, and the comparison is null both on total
findings and on CRITICAL+HIGH (U = 1017.0, p = 0.7131, delta 0.046). The useful
number is the bootstrapped 95% CI on Cliff's delta, [-0.215, +0.260]. It spans
small effects in both directions, so the data cannot rule out that either
cohort is moderately worse than the other. Equivalence is not shown, only not
refuted, which is how Section 3.10 puts it.

## Hypotheses

**H1 — more CRITICAL/HIGH than the production baseline. Supported.** Pooled
U = 510.0, p = 0.0003, δ = 0.889; all five models survive correction
(p_Holm 0.0015–0.0046, δ 0.778–1.000). The thesis treats H1 descriptively
because it runs no test against the CRI; these tests establish it
inferentially.

**H2 — failures are omissions rather than commissions. Supported
descriptively.** Classification is a deterministic check-ID rule, not a
per-finding judgement: `COMMISSION_CHECKS` in `analyze.py` lists the 19 checks
that fail only when a configuration actively writes an insecure value
(`cidr_blocks = ["0.0.0.0/0"]`, `map_public_ip_on_launch = true`,
`http_tokens = "optional"`), and every other check is an omission.
`failure_mode_map.csv` publishes that mapping per check with its rationale and
matches the code exactly. Because the rule is applied identically to every
finding there are no raters and no inter-rater statistic to report; equally,
the split is a property of the classification rule, so no significance test is
appropriate. All 2,662 LLM findings across 137 distinct check IDs (Checkov
1,812, Trivy 850) are policy failures on code that parsed and validated, with
zero syntax failures.

**H3 — prompting reduces findings but misses the zero-critical bar.
Supported.** The second clause is unambiguous: 39 of 90 security-aware files
still carry at least one CRITICAL, and 79 of 90 carry at least one CRITICAL or
HIGH (64 CRITICAL and 370 HIGH in total). No model reaches the zero-critical
CI/CD standard. The reduction clause holds descriptively for all five models
and inferentially for two.

**H4 — LLM output falls between the two baselines. Not testable
inferentially.** TerraGoat is a single artefact (230 failed, 7 CRITICAL,
101 HIGH), and one observation admits no test. The ordering holds descriptively
on the per-resource density basis from `reanalyze.py` (CRI 0.00 < LLM 1.12 <
TerraGoat 4.39), and the LLM-vs-CRI half is established by the H1 tests above.
The LLM-vs-TerraGoat half carries no p-value.

**H5 — Chinese models comparable to Western. Not confirmable as worded.** The
test is null, but a null test cannot confirm comparability. The confidence
interval quoted above is the operative number. A formal equivalence test would
need a pre-specified margin wider than δ = 0.26, which is not defensible to set
after the fact.
