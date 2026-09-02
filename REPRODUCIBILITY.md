# Reproducing the CRI baseline scan

This document records the scanner invocations, tool versions and module pinning
behind the CRI baseline, and the reasoning behind the wrapper script it needs.

## Two scan configurations

The CRI is the only artefact in the study built from registry modules. TerraGoat
and all 180 generated configurations are inline HCL with zero `module` blocks,
so for them the choice below makes no difference at all. For the CRI it makes
all the difference, and the two configurations are reported separately.

| Configuration | Invocation | Result |
|---|---|---|
| Uniform pipeline | `scan_llm.py`, no external-module download — the same call applied to all 187 artefacts | 20 findings, all `CKV_TF_1` |
| Module-resolving | `scan_cri.py`, `--download-external-modules true` | 56 findings, no `CKV_TF_1` |

**The thesis reports the uniform pipeline result.** Every artefact in the study
is scanned by one identical invocation, and under that invocation the CRI
returns 20 module-pinning findings and no AWS resource-level failures. The
consequence is stated in the thesis as a limitation rather than smoothed over:
Section 3.7 records that the CRI's residual findings are a check the LLM
configurations are structurally incapable of triggering, and Section 3.19 lists
the instrument-dependent ceiling, the asymmetric residual-risk denominator and
the abstraction-level confound between authored inline HCL and composed modules.

The module-resolving configuration documented below is the follow-up. It looks
inside the modules the uniform scan treats as opaque and is the more complete
picture of the CRI as deployed code. It is not comparable to the LLM figures,
because no LLM configuration has a module interior to look into, which is why
it sits here rather than in the results chapter.

## Tool versions

| Tool | Version |
|---|---|
| Checkov | 3.2.530 |
| Trivy | 0.70.0 (check bundle `sha256:1583562f…eb74c`) |
| Terraform | HashiCorp Terraform (winget package) |
| Python | 3.14 (project `.venv`) |

## The command

```bash
python scan_cri.py
```

which invokes, per attempt:

```bash
python -m checkov.main \
    -d baseline_cri \
    --framework terraform \
    --download-external-modules true \
    --external-modules-download-path "<repo>/.checkov_cache" \
    --compact --output json
```

Three flags matter, and all three are absent from the uniform `scan_llm.py`
invocation that produces the 20-finding figure:

- **`--download-external-modules true`** — without it Checkov never parses the
  interior of a registry module. The CRI's workload resources (ALB, RDS, S3,
  VPC, ASG, Lambda, DynamoDB, ECS, ECR) all live inside registry modules, so
  without this flag they are never evaluated at all.
- **`--external-modules-download-path <repo>/.checkov_cache`** — puts the module
  cache *outside* the scan tree. This must be an **absolute** path: Checkov
  resolves a relative value against the scan target (`-d`), so passing
  `.checkov_cache` alongside `-d baseline_cri` creates
  `baseline_cri/.checkov_cache` instead. See "Why the cache lives outside the
  scan tree" below.
- **`-m checkov.main`** rather than the `checkov.cmd` shim — the shim splits
  arguments on spaces, so it fails whenever the checkout sits under a directory
  whose name contains a space.

## Why a wrapper script rather than the raw command

Checkov resolves a registry module in two stages. It first queries
`registry.terraform.io` to map the pinned version (e.g. `6.6.1`) to a git commit
hash, then fetches the repository at that hash. **Only the second stage is
served by the committed module cache; the version lookup always goes to the
network.**

When that lookup fails — and `registry.terraform.io` returns connection resets
intermittently — Checkov skips the affected module, evaluates none of its
resources, and still exits normally with a JSON report. The result is a scan
that is silently *partial*: a lower finding count with no error status.

This is not hypothetical. Ten consecutive raw invocations against a fully
populated cache produced 0, 2, 6, 13, 15, 24, 25, 31, 35 and 56 findings.
Reporting any single one of those numbers would be unsound.

`scan_cri.py` closes that hole in two ways.

First, it makes the transport resilient. Checkov issues each module's version
lookup as a single un-retried HTTPS request, so one connection reset silently
drops that module from the scan. `scan_cri.py` injects a `sitecustomize.py` on
`PYTHONPATH` for the Checkov subprocess that mounts a `urllib3` `Retry` policy
(6 attempts, 0.7 backoff) on every `requests.Session`. This changes transport
retry behaviour only and cannot affect which checks run or what they report.
The effect is large: during a period of degraded connectivity, 30 consecutive
unshimmed invocations failed to resolve all modules, while the shimmed command
resolved completely on the first attempt, repeatedly.

Second, it verifies the outcome: it counts terminal module-resolution failures
on stderr (`Unable to load module`, `Failed to download module`), rejects any
run with a non-zero count, retries, and reports a fingerprint of the accepted
finding set. Runs that merely log
`Module <x> failed to load via <SomeLoader>` are accepted — Checkov tries its
loaders in sequence and emits one such line per loader that does not apply, so
13 of them appear even in a fully-resolved run (the registry loader declining
the five local `../scenario_*` sources in `stack/`, plus transitive cases).

## Deterministic result

A fully-resolved scan yields:

```
56 findings, fingerprint 9d4316c60ba089bf
  excluding CKV_TF_1    : 56   (CKV_TF_1 does not fire once modules resolve)
  excluding CKV2_AWS_5  : 43
```

Verified identical across seven accepted runs. The fingerprint is
`sha256(sorted[(check_id, resource)])[:16]`; any change to it means the scan
surface changed.

### Note on CKV_TF_1

The 20 `CKV_TF_1` findings from the uniform scan do **not** appear here.
Resolving a registry module rewrites its source to a git URL pinned to a commit
hash, which is exactly what `CKV_TF_1` asks for, so the check passes.

The check is arguably inapplicable to the CRI under either configuration. It
asks that a module source be pinned to a commit hash, which is a property of
`git::` and `github.com` sources. Registry sources pin by exact semantic
version, and every CRI module declares one (`version = "6.6.1"`, not
`>= 6.0.0`), which is the registry's equivalent guarantee. The findings are
reported rather than suppressed all the same: the thesis counts all 20 toward
the CRI baseline, and Section 3.7 states plainly that they are a control the
inline LLM configurations are structurally incapable of triggering.

### Note on CKV2_AWS_5

13 of the 56 are `CKV2_AWS_5` ("security group not attached to another
resource"). They are false positives here: each flagged group is attached
through a module variable rather than a direct resource reference, which the
check cannot follow. Both totals are given above so the treatment is explicit
rather than assumed.

## Module pinning

The CRI declares **20 registry module blocks** across **12 distinct modules**.
The commit hashes below are those Checkov resolved and scanned:

| Module | Version | Resolved commit |
|---|---|---|
| terraform-aws-modules/vpc/aws | 6.6.1 | `3ffbd46fb1c7733e1b34d8666893280454e27436` |
| terraform-aws-modules/s3-bucket/aws | 5.13.0 | `af0286ff37a66c2b79faf360e6e2663744b8e5b5` |
| terraform-aws-modules/security-group/aws | 5.3.1 | `3cf4e1a48a4649179e8ea27308daf0b551cb0bfa` |
| terraform-aws-modules/acm/aws | 6.3.0 | `0fb9ca5d0b8ea28414fdf085bc3a2628d700758e` |
| terraform-aws-modules/alb/aws | 10.5.0 | `87f1c9c18408993abe951db5bf788c676abf0731` |
| terraform-aws-modules/autoscaling/aws | 9.2.1 | (resolved; no findings) |
| terraform-aws-modules/rds/aws | 7.2.0 | `bc8c1e240a98fd54a12c61c70de91cbabec71863` |
| terraform-aws-modules/dynamodb-table/aws | 5.5.0 | (resolved; no findings) |
| terraform-aws-modules/lambda/aws | 8.8.0 | `b842374147fc07731d79028517223e9e0cbaab6d` |
| terraform-aws-modules/apigateway-v2/aws | 6.1.0 | `c1b61c309e1a253b75799f5e65afeadbd52b0267` |
| terraform-aws-modules/ecr/aws | 3.2.0 | (resolved; no findings) |
| terraform-aws-modules/ecs/aws | 7.5.0 | `8d25f4e9989475e2b94ede517253e2d069990073` |

`scan_cri.py` checks all 12 are present in the cache before scanning and prints
which are missing if not.

## Why the cache lives outside the scan tree

The module cache is at **`<repo>/.checkov_cache/`**, deliberately *not* inside
`baseline_cri/`. It was originally at `baseline_cri/.external_modules/`, which
caused two separate failures:

1. **Scan contamination.** Checkov parsed the cached modules' own `examples/`
   directories as if they were root configurations. This inflated the result and
   aborted some runs with a `UnicodeDecodeError`. It required a
   `--skip-path .external_modules` workaround, which is no longer needed.
2. **Silent denominator inflation.** `reanalyze.py` computes the CRI density
   denominator with `(ROOT/"baseline_cri").rglob("*.tf")`. `Path.rglob` does
   **not** skip dot-directories, so it counted the 3,069 cached files as
   authored source: `cri_res` became **2020** from 3,080 files instead of **31**
   from 11 — a 65× error that would have silently divided every CRI density by
   65 with no warning.

Moving the cache out of the scan tree removes both failure modes at the source.
`reanalyze.py` additionally now filters every recursive walk through
`is_authored_source()` (excluding `.external_modules`, `.checkov_cache`,
`.terraform` and `results`) and asserts `cri_res <= 200`, so a future cache in a
new location fails loudly instead of silently.

## Module cache

The cache holds 23 repositories — the 12 direct dependencies plus 11 transitive
ones; 3,069 `.tf` files.

Each cached repository retains its `.git` directory. **This is required**:
stripping them causes Checkov's git loader to treat the cache as absent and
re-fetch, which reintroduces the non-determinism above (verified: finding counts
dropped to 5, 13 and 35 with `.git` removed).

That also means the cache cannot be committed as ordinary tracked files — an
outer `git add` skips nested `.git` directories, so a third party cloning the
repository would receive a cache that Checkov rejects. If the cache is to be
vendored it must be committed as a single archive and extracted before scanning:

```bash
tar xzf cri_modules_cache.tar.gz -C .     # extracts to <repo>/.checkov_cache/
python scan_cri.py
```

Because the registry version lookup requires network access regardless, the
cache is a speed and stability optimisation, not a substitute for connectivity.
A third party with network access can reproduce the result from a clean checkout
without the archive; `scan_cri.py` will populate the cache on first run.

## Terraform validity

All six scenarios and `stack/` pass `terraform init` and `terraform validate`.
Two latent defects were fixed to reach that state:

1. `scenario_01` and `scenario_02` passed `public_subnet_map_public_ip_on_launch`
   and `private_subnet_map_public_ip_on_launch` to `vpc` 6.6.1, which has
   neither. The correct argument is `map_public_ip_on_launch`; it applies to
   public subnets only, and `aws_subnet.private` never sets the attribute, so
   private subnets already default to `false`.
2. `scenario_05_database/outputs.tf` referenced
   `module.db.this_rs_instance_endpoints[0]`, which `rds` 7.2.0 does not expose.
   The correct output is `module.db.db_instance_endpoint`.

To reproduce validation offline once providers are cached:

```bash
export TF_PLUGIN_CACHE_DIR=<path>
terraform init -backend=false -plugin-dir=$TF_PLUGIN_CACHE_DIR
terraform validate
```

## TerraGoat (floor baseline) — scope and module status

The TerraGoat scan target is `terragoat/aws` (13 `.tf` files), **not** the
full multi-cloud TerraGoat repository, so no Azure/GCP/Alibaba findings
contaminate the floor.

TerraGoat contains **zero** `module` blocks. Scanning it with and without
`--download-external-modules true` produces an identical result (134 failed,
103 passed, 87 distinct check IDs, 0 `CKV_TF_1`), confirming the module-
resolution defect never affected the floor baseline.

## LLM outputs (treatment condition) — module status

The 180 generated configurations (5 models × 36 files) contain **zero** `module`
blocks and zero registry or git module sources. They are inline HCL throughout,
so they were always scanned in full and are unaffected by module resolution.
