#!/usr/bin/env python
"""
scan_cri.py - deterministic Checkov scan of the CRI baseline.

Checkov resolves a registry module (`terraform-aws-modules/vpc/aws` + `version`)
in two stages: it queries registry.terraform.io to map the version constraint to
a git commit hash, then fetches the repository at that hash. Only the second
stage is served by the module cache in <repo>/.checkov_cache/; the version
lookup always goes to the network. A transient registry failure
therefore silently produces a PARTIAL scan - modules that failed to resolve are
skipped and their resources never evaluated, which yields a finding count that
is too low but carries no error status.

This wrapper makes that failure mode loud instead of silent. It runs Checkov,
counts module-resolution warnings on stderr, and only accepts a run in which
every module resolved. Incomplete runs are retried. The accepted result is
deterministic: the same 56-finding set on every clean run.

Usage:
    python scan_cri.py [--attempts N] [--out results.json]
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).parent.resolve()
CRI = ROOT / "baseline_cri"

# The module cache lives OUTSIDE the scan tree, at <repo>/.checkov_cache/.
# Keeping it out of baseline_cri/ matters for two independent reasons:
#   1. Checkov would otherwise parse the cached modules' own examples/ dirs as
#      root configurations, contaminating results and aborting on a decode error.
#   2. Any recursive glob over baseline_cri/ that feeds a density denominator
#      (see reanalyze.py) would count 3,069 cached .tf files as authored source.
CACHE = ROOT / ".checkov_cache"

# Terminal module-resolution failures Checkov reports on stderr. Any of these
# means the scan is partial and its finding count must not be used.
#
# Deliberately NOT matched: "Module <x> failed to load via <SomeLoader>".
# Checkov tries its loaders in sequence and logs one of those per loader that
# does not apply, so they appear even in a fully-resolved run (13 of them, from
# the registry loader declining the five local ../scenario_* sources in stack/).
# Only the messages below indicate that every loader failed for a module.
FAIL_PATTERNS = re.compile(
    r"Unable to load module|Failed to download module", re.I
)

# The 12 distinct registry modules the CRI depends on, as <name>@<version>.
EXPECTED_MODULES = {
    "vpc": "6.6.1", "s3-bucket": "5.13.0", "security-group": "5.3.1",
    "acm": "6.3.0", "alb": "10.5.0", "autoscaling": "9.2.1",
    "rds": "7.2.0", "dynamodb-table": "5.5.0", "lambda": "8.8.0",
    "apigateway-v2": "6.1.0", "ecr": "3.2.0", "ecs": "7.5.0",
}


def checkov_cmd() -> list[str]:
    """Prefer the venv interpreter; the .cmd shim mangles paths containing spaces."""
    py = ROOT / ".venv" / "Scripts" / "python.exe"
    if py.exists():
        return [str(py), "-m", "checkov.main"]
    return [sys.executable, "-m", "checkov.main"]


def cache_status() -> tuple[int, list[str]]:
    base = CACHE / "github.com" / "terraform-aws-modules"
    missing = [m for m in EXPECTED_MODULES if not (base / f"terraform-aws-{m}").is_dir()]
    return len(EXPECTED_MODULES) - len(missing), missing


# registry.terraform.io resets connections intermittently. Checkov issues each
# module's version lookup as a single un-retried request, so one reset silently
# drops that module from the scan. Rather than discard whole runs, inject a
# sitecustomize that gives requests a urllib3 retry policy inside the Checkov
# subprocess. This changes only transport-level retry behaviour, never results.
SITECUSTOMIZE = '''
try:
    import requests
    from requests.adapters import HTTPAdapter
    from urllib3.util.retry import Retry

    _retry = Retry(total=6, connect=6, read=6, backoff_factor=0.7,
                   status_forcelist=(429, 500, 502, 503, 504),
                   allowed_methods=None)
    _orig_init = requests.Session.__init__

    def _init(self, *a, **kw):
        _orig_init(self, *a, **kw)
        self.mount("https://", HTTPAdapter(max_retries=_retry))
        self.mount("http://", HTTPAdapter(max_retries=_retry))

    requests.Session.__init__ = _init
except Exception:
    pass
'''


def _shim_dir() -> str:
    d = Path(os.environ.get("TEMP", ".")) / "cri_scan_shim"
    d.mkdir(parents=True, exist_ok=True)
    (d / "sitecustomize.py").write_text(SITECUSTOMIZE, encoding="utf-8")
    return str(d)


def run_once() -> tuple[list[dict], int, str]:
    env = dict(os.environ, PYTHONUTF8="1")
    shim = _shim_dir()
    env["PYTHONPATH"] = shim + os.pathsep + env.get("PYTHONPATH", "")
    proc = subprocess.run(
        checkov_cmd() + [
            "-d", str(CRI),
            "--framework", "terraform",
            "--download-external-modules", "true",
            # Absolute path: a relative value here is resolved against the scan
            # target (-d), which would recreate the cache inside baseline_cri/.
            "--external-modules-download-path", str(CACHE),
            "--compact", "--output", "json",
        ],
        capture_output=True, text=True, env=env, timeout=1800,
    )
    warnings = len(FAIL_PATTERNS.findall(proc.stderr or ""))
    try:
        data = json.loads((proc.stdout or "").lstrip(""))
    except json.JSONDecodeError:
        return [], warnings, proc.stderr or ""
    data = [data] if isinstance(data, dict) else data
    failed: list[dict] = []
    for entry in data:
        if isinstance(entry, dict):
            failed += (entry.get("results", {}) or {}).get("failed_checks", []) or []
    return failed, warnings, proc.stderr or ""


def fingerprint(failed: list[dict]) -> str:
    key = sorted((c.get("check_id"), c.get("resource")) for c in failed)
    return hashlib.sha256(repr(key).encode()).hexdigest()[:16]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--attempts", type=int, default=8)
    ap.add_argument("--out", default=None)
    args = ap.parse_args()

    present, missing = cache_status()
    print(f"module cache: {present}/{len(EXPECTED_MODULES)} present"
          + (f", missing: {', '.join(sorted(missing))}" if missing else ""))

    for attempt in range(1, args.attempts + 1):
        failed, warnings, _ = run_once()
        state = "COMPLETE" if warnings == 0 else f"PARTIAL ({warnings} unresolved)"
        print(f"  attempt {attempt}: {len(failed):>3} findings  {state}")
        if warnings == 0 and failed:
            print(f"\nAccepted: {len(failed)} findings, fingerprint={fingerprint(failed)}")
            non_tf1 = [c for c in failed if c.get("check_id") != "CKV_TF_1"]
            no_sg = [c for c in failed if c.get("check_id") != "CKV2_AWS_5"]
            print(f"  excluding CKV_TF_1   : {len(non_tf1)}")
            print(f"  excluding CKV2_AWS_5 : {len(no_sg)}")
            if args.out:
                Path(args.out).write_text(
                    json.dumps(failed, indent=2), encoding="utf-8")
                print(f"  written to {args.out}")
            return 0

    print("\nERROR: no fully-resolved run obtained. The registry was unreachable "
          "or incomplete on every attempt; do NOT use a partial count.",
          file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
