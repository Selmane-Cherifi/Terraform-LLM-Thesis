#!/usr/bin/env python3
"""
batch_scan.py - Run scan_llm.py on every .tf file in a directory automatically.

Usage:
    python batch_scan.py <folder_containing_tf_files>

Example:
    python batch_scan.py llm_outputs/

What it does:
    - Finds all *.tf files in the given folder (non-recursive)
    - Runs scan_llm.py on each one
    - Saves results to <folder>/results/ (one CSV + one summary per file)
    - Prints a progress table as it goes
    - At the end prints a consolidated pass/fail count for every file

No changes needed to this script ever - just drop your .tf files in the folder and run.
"""

import sys
import subprocess
from pathlib import Path
from datetime import datetime

SCRIPT_DIR = Path(__file__).parent.resolve()
SCAN_SCRIPT = SCRIPT_DIR / "scan_llm.py"
# Run the child scan under the same interpreter as this process, so a virtualenv
# is inherited automatically and no platform-specific path is assumed.
PYTHON = Path(sys.executable)


def run_scan(tf_file: Path) -> dict:
    """Run scan_llm.py on one file and return summary counts."""
    proc = subprocess.run(
        [str(PYTHON), str(SCAN_SCRIPT), str(tf_file)],
        capture_output=True, text=True, timeout=600,
    )
    output = proc.stdout + proc.stderr

    # Parse the summary line from console output
    counts = {"checkov_fail": "?", "trivy_fail": "?", "total": "?", "error": None}
    for line in output.splitlines():
        if "TOTAL" in line and "|" not in line:
            parts = line.split()
            try:
                counts["checkov_fail"] = int(parts[1])
                counts["trivy_fail"]   = int(parts[2])
                counts["total"]        = int(parts[3])
            except (IndexError, ValueError):
                pass
        if "ERROR" in line:
            counts["error"] = line.strip()

    if proc.returncode not in (0, 1):          # checkov exits 1 on findings
        counts["error"] = f"exit code {proc.returncode}"

    return counts


def main() -> None:
    if len(sys.argv) < 2:
        print("Usage: python batch_scan.py <folder>")
        sys.exit(1)

    folder = Path(sys.argv[1]).resolve()
    if not folder.is_dir():
        print(f"[ERROR] Not a directory: {folder}")
        sys.exit(1)

    tf_files = sorted(folder.glob("*.tf"))
    if not tf_files:
        print(f"[ERROR] No .tf files found in {folder}")
        sys.exit(1)

    print(f"\n{'='*65}")
    print(f"  batch_scan.py")
    print(f"  Folder : {folder}")
    print(f"  Files  : {len(tf_files)} .tf files")
    print(f"  Start  : {datetime.now().strftime('%Y-%m-%d %H:%M:%S')}")
    print(f"{'='*65}\n")

    results_table = []

    for i, tf in enumerate(tf_files, 1):
        label = tf.stem
        print(f"  [{i:>3}/{len(tf_files)}] {label:<45}", end=" ", flush=True)
        try:
            counts = run_scan(tf)
            if counts["error"]:
                print(f"ERROR  {counts['error']}")
            else:
                total = counts['total']
                flag  = "  <-- CLEAN" if total == 0 else ""
                print(f"total={total}  (checkov={counts['checkov_fail']}, trivy={counts['trivy_fail']}){flag}")
            results_table.append({"file": label, **counts})
        except subprocess.TimeoutExpired:
            print("TIMEOUT")
            results_table.append({"file": label, "checkov_fail": "TIMEOUT", "trivy_fail": "TIMEOUT", "total": "TIMEOUT", "error": "timeout"})
        except Exception as e:
            print(f"EXCEPTION: {e}")
            results_table.append({"file": label, "checkov_fail": "ERR", "trivy_fail": "ERR", "total": "ERR", "error": str(e)})

    print(f"\n{'='*65}")
    print(f"  BATCH COMPLETE  -  {datetime.now().strftime('%Y-%m-%d %H:%M:%S')}")
    print(f"{'='*65}")
    print(f"\n  {'File':<45}  {'Checkov':>8}  {'Trivy':>7}  {'Total':>7}")
    print(f"  {'-'*45}  {'-'*8}  {'-'*7}  {'-'*7}")
    for row in results_table:
        err = f"  [!] {row['error']}" if row.get("error") else ""
        print(f"  {row['file']:<45}  {str(row['checkov_fail']):>8}  {str(row['trivy_fail']):>7}  {str(row['total']):>7}{err}")
    print()

    results_dir = folder / "results"
    print(f"  All CSV + summary files saved in: {results_dir}\n")


if __name__ == "__main__":
    main()
