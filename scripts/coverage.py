#!/usr/bin/env python3
"""Line coverage of xq's sources, from the JSON that `swift test --enable-code-coverage` writes.

    swift test --enable-code-coverage
    scripts/coverage.py                      # a table per target and per file
    scripts/coverage.py --min 80             # also fail (exit 1) when the total is below 80 %

The total counts Sources/XQCore and Sources/xq. Sources/XQMenu (the SwiftUI menu bar app) is not linked into the
tests, so it is left out. On GitHub Actions the table also goes to the job summary ($GITHUB_STEP_SUMMARY).
"""
import argparse
import json
import os
import subprocess
import sys

COUNTED = ("XQCore/", "xq/")


def codecov_path():
    out = subprocess.run(["swift", "test", "--show-codecov-path"], capture_output=True, text=True, check=True)
    return out.stdout.strip()


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--json", help="the coverage JSON (default: swift test --show-codecov-path)")
    parser.add_argument("--min", type=float, default=0, help="fail when the total line coverage is below this percent")
    args = parser.parse_args()

    with open(args.json or codecov_path()) as f:
        data = json.load(f)
    rows = []
    for entry in data["data"][0]["files"]:
        name = entry["filename"]
        if "/Sources/" not in name or "/.build/" in name:
            continue
        rel = name.split("/Sources/", 1)[1]
        if not rel.startswith(COUNTED):
            continue
        lines = entry["summary"]["lines"]
        rows.append((rel, lines["covered"], lines["count"]))
    if not rows:
        sys.exit("no coverage for Sources/ in the JSON: run swift test --enable-code-coverage first")

    def pct(covered, count):
        return 100.0 * covered / count if count else 100.0

    covered = sum(r[1] for r in rows)
    count = sum(r[2] for r in rows)
    total = pct(covered, count)
    table = ["| | Lines | Covered |", "|---|---:|---:|", f"| **Total** | {covered} / {count} | **{total:.1f} %** |"]
    for target in COUNTED:
        c = sum(r[1] for r in rows if r[0].startswith(target))
        n = sum(r[2] for r in rows if r[0].startswith(target))
        table.append(f"| Sources/{target.rstrip('/')} | {c} / {n} | {pct(c, n):.1f} % |")
    table += ["", "| File | Lines | Covered |", "|---|---:|---:|"]
    for rel, c, n in sorted(rows, key=lambda r: (pct(r[1], r[2]), r[0])):
        table.append(f"| {rel} | {c} / {n} | {pct(c, n):.1f} % |")
    text = "\n".join(["## Line coverage", ""] + table) + "\n"
    sys.stdout.write(text)
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a") as f:
            f.write(text)
    if total < args.min:
        sys.stderr.write(f"Line coverage {total:.1f} % is below the minimum of {args.min:.1f} %\n")
        sys.exit(1)


if __name__ == "__main__":
    main()
