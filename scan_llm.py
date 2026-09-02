#!/usr/bin/env python3
"""
scan_llm.py - Automated Checkov + Trivy scanner for LLM-generated Terraform configs.

Usage:
    python scan_llm.py <terraform_file_or_directory>

Examples:
    python scan_llm.py chatgpt_scenario_01_attempt_1.tf
    python scan_llm.py gemini_scenario_03_secure_prompt.tf
    python scan_llm.py ./claude_scenario_04/

The output files are named after the input file - just rename your .tf file for each
LLM attempt and re-run. No changes to this script are ever needed.

Output (written to a results/ folder next to the input):
    results/<stem>_findings.csv  - one row per failed check (both tools combined)
    results/<stem>_summary.txt   - human-readable pass/fail table by severity
"""

import sys
import os
import json
import subprocess
import csv
from datetime import datetime
from pathlib import Path

# --- Tool discovery ---

SCRIPT_DIR = Path(__file__).parent.resolve()
_IS_WINDOWS = sys.platform == "win32"


def find_checkov() -> list[str]:
    """Return a command list to invoke checkov (handles Windows .cmd wrapper)."""
    venv_scripts = SCRIPT_DIR / ".venv" / "Scripts"

    # On Windows prefer checkov.cmd (batch wrapper that invokes the right python)
    if _IS_WINDOWS:
        cmd_path = venv_scripts / "checkov.cmd"
        if cmd_path.exists():
            return [str(cmd_path)]
        # Fall back to running via the venv python directly
        py_path = venv_scripts / "python.exe"
        if py_path.exists():
            return [str(py_path), "-m", "checkov"]

    # Unix: plain script
    script_path = venv_scripts / "checkov"
    if script_path.exists():
        return [str(script_path)]

    import shutil
    path = shutil.which("checkov")
    if path:
        return [path]

    raise FileNotFoundError("checkov not found. Install with:  pip install checkov")


def find_trivy() -> str:
    import shutil

    # 1. System PATH
    path = shutil.which("trivy")
    if path:
        return path

    # 2. VS Code extension (Aqua Security Trivy extension - Windows)
    vscode_ext = Path(os.environ.get("USERPROFILE", "")) / ".vscode" / "extensions"
    if vscode_ext.exists():
        for ext_dir in sorted(vscode_ext.iterdir(), reverse=True):
            candidate = ext_dir / "trivy.exe"
            if candidate.exists():
                return str(candidate)

    # 3. Common manual install locations (Windows)
    for loc in [
        Path("C:/ProgramData/trivy/trivy.exe"),
        Path("C:/tools/trivy/trivy.exe"),
        Path(os.environ.get("USERPROFILE", "")) / "Downloads" / "trivy.exe",
    ]:
        if loc.exists():
            return str(loc)

    raise FileNotFoundError(
        "trivy not found. Download from: https://github.com/aquasecurity/trivy/releases"
    )


# --- Runners ---

def run_checkov(target: Path, checkov_cmd: list[str]) -> dict:
    """Run Checkov with JSON output and return parsed result (or empty dict on error)."""
    cmd = checkov_cmd + [
        "--framework", "terraform",
        "--output", "json",
        "--compact",
    ]
    if target.is_dir():
        cmd += ["-d", str(target)]
    else:
        cmd += ["-f", str(target)]

    proc = subprocess.run(cmd, capture_output=True, text=True, timeout=300)
    raw = proc.stdout.strip()
    if not raw:
        return {}
    try:
        data = json.loads(raw)
        # Checkov sometimes returns a list when multiple frameworks are detected.
        if isinstance(data, list):
            # Merge all results into one dict
            merged = {"results": {"passed_checks": [], "failed_checks": [], "skipped_checks": []}}
            for entry in data:
                r = entry.get("results", {})
                merged["results"]["passed_checks"] += r.get("passed_checks", [])
                merged["results"]["failed_checks"] += r.get("failed_checks", [])
                merged["results"]["skipped_checks"] += r.get("skipped_checks", [])
            return merged
        return data
    except json.JSONDecodeError:
        return {}


def run_trivy(target: Path, trivy_bin: str) -> dict:
    """Run Trivy config scan with JSON output and return parsed result."""
    cmd = [
        trivy_bin, "config",
        "--format", "json",
        "--exit-code", "0",   # don't treat findings as process failure
        "--quiet",
        str(target),
    ]
    proc = subprocess.run(cmd, capture_output=True, text=True, timeout=300)
    raw = proc.stdout.strip()
    if not raw:
        return {}
    try:
        return json.loads(raw)
    except json.JSONDecodeError:
        return {}


# --- Parsers ---

SEVERITY_ORDER = ["CRITICAL", "HIGH", "MEDIUM", "LOW", "INFO", "UNKNOWN"]

# Checkov open-source does not return severity via JSON (Prisma Cloud API required).
# Severities come from severity_map.py, the single source of truth shared with
# analyze.py / reanalyze.py. Do not add entries here.
from severity_map import CHECKOV_SEVERITY, severity_for  # noqa: E402


def _checkov_severity(check_id: str) -> str:
    """Return the severity for a Checkov check ID, falling back to UNKNOWN."""
    return severity_for(check_id)


def _normalize_severity(raw: str | None) -> str:
    if not raw:
        return "UNKNOWN"
    return raw.upper() if raw.upper() in SEVERITY_ORDER else "UNKNOWN"


def parse_checkov(data: dict, stem: str) -> tuple[list[dict], dict]:
    """Extract failed checks and summary counts from Checkov JSON."""
    results = data.get("results", {})
    findings = []

    for check in results.get("failed_checks", []):
        check_id   = check.get("check_id", "")
        line_range = check.get("file_line_range") or []
        # Free Checkov returns null severity; use our lookup table instead.
        severity = _normalize_severity(check.get("severity"))
        if severity == "UNKNOWN":
            severity = _checkov_severity(check_id)
        findings.append({
            "llm_label":   stem,
            "tool":        "Checkov",
            "check_id":    check_id,
            "severity":    severity,
            "resource":    check.get("resource", ""),
            "description": check.get("check_name") or check.get("short_description") or check.get("description") or "",
            "status":      "FAILED",
            "line_start":  line_range[0] if line_range else "",
            "file_path":   check.get("file_path", ""),
        })

    summary = {
        "passed":  len(results.get("passed_checks", [])),
        "failed":  len(results.get("failed_checks", [])),
        "skipped": len(results.get("skipped_checks", [])),
    }
    return findings, summary


def parse_trivy(data: dict, stem: str) -> tuple[list[dict], dict]:
    """Extract misconfigurations and summary counts from Trivy JSON."""
    findings  = []
    total_pass = 0

    for result in data.get("Results", []):
        # Read passed count from MisconfSummary (passed checks are not listed individually)
        summary_block = result.get("MisconfSummary") or {}
        total_pass += summary_block.get("Successes", 0)

        misconfs    = result.get("Misconfigurations") or []
        target_file = result.get("Target", "")

        for m in misconfs:
            if m.get("Status", "") != "FAIL":
                continue
            cause = m.get("CauseMetadata") or {}
            findings.append({
                "llm_label":   stem,
                "tool":        "Trivy",
                "check_id":    m.get("ID", ""),
                "severity":    _normalize_severity(m.get("Severity")),
                "resource":    cause.get("Resource", ""),
                "description": m.get("Title", ""),
                "status":      "FAILED",
                "line_start":  cause.get("StartLine", ""),
                "file_path":   target_file,
            })

    summary = {
        "passed":  total_pass,
        "failed":  len(findings),
        "skipped": 0,
    }
    return findings, summary


# --- Writers ---

CSV_FIELDS = [
    "llm_label", "tool", "check_id", "severity",
    "resource", "description", "status", "line_start", "file_path",
]


def save_findings_csv(findings: list[dict], path: Path) -> None:
    with open(path, "w", newline="", encoding="utf-8") as f:
        writer = csv.DictWriter(f, fieldnames=CSV_FIELDS)
        writer.writeheader()
        writer.writerows(findings)


def _sev_counts(findings: list[dict]) -> dict:
    counts = {s: 0 for s in SEVERITY_ORDER}
    for f in findings:
        counts[f["severity"]] = counts.get(f["severity"], 0) + 1
    return counts


def save_summary_txt(
    stem: str,
    ck_findings: list[dict], ck_sum: dict,
    tv_findings: list[dict], tv_sum: dict,
    path: Path,
    scan_time: str,
) -> None:

    ck_sev = _sev_counts(ck_findings)
    tv_sev = _sev_counts(tv_findings)

    def sev_rows(sev_counts):
        rows = []
        for s in SEVERITY_ORDER:
            if sev_counts[s] > 0:
                rows.append(f"    {s:<10}  {sev_counts[s]:>5}")
        return rows or ["    (none)"]

    lines = [
        "=" * 65,
        f"  LLM SCAN RESULTS - {stem}",
        f"  Scanned: {scan_time}",
        "=" * 65,
        "",
        "  CHECKOV",
        f"  {'-'*40}",
        f"  Passed : {ck_sum['passed']}",
        f"  Failed : {ck_sum['failed']}",
        f"  Skipped: {ck_sum['skipped']}",
        "",
        "  Failed by severity:",
        *sev_rows(ck_sev),
        "",
        "  TRIVY",
        f"  {'-'*40}",
        f"  Passed : {tv_sum['passed']}",
        f"  Failed : {tv_sum['failed']}",
        "",
        "  Failed by severity:",
        *sev_rows(tv_sev),
        "",
        "  COMBINED FAILURES",
        f"  {'-'*40}",
        f"  {'Severity':<10}  {'Checkov':>8}  {'Trivy':>7}  {'Total':>7}",
        f"  {'-'*10}  {'-'*8}  {'-'*7}  {'-'*7}",
    ]

    grand_total = 0
    for s in SEVERITY_ORDER:
        total = ck_sev[s] + tv_sev[s]
        if total > 0:
            lines.append(f"  {s:<10}  {ck_sev[s]:>8}  {tv_sev[s]:>7}  {total:>7}")
            grand_total += total

    ck_total = ck_sum["failed"]
    tv_total = tv_sum["failed"]
    lines += [
        f"  {'-'*10}  {'-'*8}  {'-'*7}  {'-'*7}",
        f"  {'TOTAL':<10}  {ck_total:>8}  {tv_total:>7}  {grand_total:>7}",
        "",
    ]

    # Detailed findings table
    all_findings = sorted(
        ck_findings + tv_findings,
        key=lambda x: (SEVERITY_ORDER.index(x["severity"]), x["tool"]),
    )

    if all_findings:
        lines += [
            "  DETAILED FINDINGS",
            f"  {'-'*40}",
            f"  {'Tool':<9}  {'Severity':<10}  {'Check ID':<22}  {'Resource'}",
            f"  {'-'*9}  {'-'*10}  {'-'*22}  {'-'*30}",
        ]
        for f in all_findings:
            resource = str(f["resource"])[:35]
            lines.append(
                f"  {f['tool']:<9}  {f['severity']:<10}  {f['check_id']:<22}  {resource}"
            )
    else:
        lines += ["  No findings - all checks passed!"]

    lines += ["", "=" * 65, ""]

    with open(path, "w", encoding="utf-8", errors="replace") as fh:
        fh.write("\n".join(lines))


# --- Main ---

def main() -> None:
    if len(sys.argv) < 2:
        print(__doc__)
        sys.exit(1)

    target = Path(sys.argv[1]).resolve()
    if not target.exists():
        print(f"[ERROR] Path does not exist: {target}")
        sys.exit(1)

    stem = target.stem if target.is_file() else target.name
    scan_time = datetime.now().strftime("%Y-%m-%d %H:%M:%S")

    # Results directory sits next to the input file (or inside a directory target)
    results_dir = (target.parent if target.is_file() else target) / "results"
    results_dir.mkdir(parents=True, exist_ok=True)

    print(f"\n{'='*55}")
    print(f"  scan_llm.py")
    print(f"  Target : {target}")
    print(f"  Label  : {stem}")
    print(f"  Output : {results_dir}")
    print(f"{'='*55}\n")

    # Locate tools
    try:
        checkov_cmd = find_checkov()
        print(f"  [ok] Checkov : {' '.join(checkov_cmd)}")
    except FileNotFoundError as e:
        print(f"  [ERROR] {e}")
        sys.exit(1)

    try:
        trivy_bin = find_trivy()
        print(f"  [ok] Trivy   : {trivy_bin}")
    except FileNotFoundError as e:
        print(f"  [ERROR] {e}")
        sys.exit(1)

    print()

    # --- Checkov ---
    print("  Running Checkov ...", end=" ", flush=True)
    ck_data = run_checkov(target, checkov_cmd)
    ck_findings, ck_sum = parse_checkov(ck_data, stem)
    print(f"done  (passed={ck_sum['passed']}, failed={ck_sum['failed']}, skipped={ck_sum['skipped']})")

    # --- Trivy ---
    print("  Running Trivy   ...", end=" ", flush=True)
    tv_data = run_trivy(target, trivy_bin)
    tv_findings, tv_sum = parse_trivy(tv_data, stem)
    print(f"done  (passed={tv_sum['passed']}, failed={tv_sum['failed']})")

    print()

    # --- Save outputs ---
    findings_path = results_dir / f"{stem}_findings.csv"
    summary_path  = results_dir / f"{stem}_summary.txt"

    save_findings_csv(ck_findings + tv_findings, findings_path)
    save_summary_txt(stem, ck_findings, ck_sum, tv_findings, tv_sum, summary_path, scan_time)

    print(f"  Saved: {findings_path}")
    print(f"  Saved: {summary_path}")

    # --- Console summary ---
    ck_sev = _sev_counts(ck_findings)
    tv_sev = _sev_counts(tv_findings)
    grand = ck_sum["failed"] + tv_sum["failed"]

    print(f"\n{'-'*55}")
    print(f"  {'Severity':<10}  {'Checkov':>8}  {'Trivy':>7}  {'Total':>7}")
    print(f"  {'-'*10}  {'-'*8}  {'-'*7}  {'-'*7}")
    for s in SEVERITY_ORDER:
        total = ck_sev[s] + tv_sev[s]
        if total > 0:
            print(f"  {s:<10}  {ck_sev[s]:>8}  {tv_sev[s]:>7}  {total:>7}")
    print(f"  {'-'*10}  {'-'*8}  {'-'*7}  {'-'*7}")
    print(f"  {'TOTAL':<10}  {ck_sum['failed']:>8}  {tv_sum['failed']:>7}  {grand:>7}")
    print(f"{'-'*55}\n")


if __name__ == "__main__":
    main()
