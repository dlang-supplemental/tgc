#!/usr/bin/env python3
"""Assemble versioned benchmark pages so a new run never overwrites an old one.

Layout of the published site:

  /                 latest report (index.html + results.json), unchanged URLs
  /<version>/       frozen report for each tgc version (e.g. /v0.1.2/)
  /versions.html    list of every version's report

Reports for earlier versions are committed under benchmarks/history/<version>/
and copied into the site unless the current run already produced that version.
"""

from __future__ import annotations

import argparse
import html
import json
import shutil
import sys
from pathlib import Path


def parse_args() -> argparse.Namespace:
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--site", required=True, type=Path, help="Site directory holding the latest report")
    p.add_argument("--history", required=True, type=Path, help="Directory of frozen per-version reports")
    p.add_argument("--current", required=True, help="Version of the latest report, e.g. v0.2.0")
    return p.parse_args()


def version_key(name: str) -> tuple:
    parts = []
    for piece in name.lstrip("v").replace("-", ".").split("."):
        parts.append((0, int(piece)) if piece.isdigit() else (1, piece))
    return tuple(parts)


def main() -> int:
    args = parse_args()
    site: Path = args.site
    if not (site / "index.html").exists():
        print(f"{site}/index.html missing; render the latest report first", file=sys.stderr)
        return 1

    current_dir = site / args.current
    current_dir.mkdir(parents=True, exist_ok=True)
    shutil.copy2(site / "results.json", current_dir / "results.json")
    # The copy sits one level down, so point its "All versions" link up.
    page = (site / "index.html").read_text(encoding="utf-8")
    page = page.replace('href="versions.html"', 'href="../versions.html"')
    (current_dir / "index.html").write_text(page, encoding="utf-8", newline="\n")

    if args.history.exists():
        for src in sorted(args.history.iterdir()):
            if not src.is_dir() or src.name == args.current:
                continue
            dst = site / src.name
            if dst.exists():
                shutil.rmtree(dst)
            shutil.copytree(src, dst)

    rows = []
    versions = sorted((d for d in site.iterdir() if d.is_dir() and d.name.startswith("v")),
                      key=lambda d: version_key(d.name), reverse=True)
    for d in versions:
        generated = commit = ""
        rj = d / "results.json"
        if rj.exists():
            try:
                data = json.loads(rj.read_text(encoding="utf-8"))
                generated = data.get("generated_at", "")
                commit = (data.get("commit") or "")[:7]
            except (OSError, json.JSONDecodeError):
                pass
        latest = " (latest)" if d.name == args.current else ""
        rows.append(
            f'<tr><td><a href="{html.escape(d.name)}/">{html.escape(d.name)}</a>{latest}</td>'
            f"<td><code>{html.escape(commit)}</code></td><td>{html.escape(generated)}</td>"
            f'<td><a href="{html.escape(d.name)}/results.json">results.json</a></td></tr>'
        )

    page = f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>tgc benchmark reports by version</title>
<style>
body {{ font-family: system-ui, sans-serif; max-width: 52rem; margin: 2rem auto; padding: 0 1rem; }}
table {{ border-collapse: collapse; width: 100%; }}
th, td {{ text-align: left; padding: .4rem .6rem; border-bottom: 1px solid #ddd; }}
</style>
</head>
<body>
<h1>tgc benchmark reports by version</h1>
<p>Each version keeps its own report, so a new run never overwrites an earlier one.
The <a href="./">latest report</a> is also served at the site root.</p>
<table>
<thead><tr><th>Version</th><th>Commit</th><th>Generated (UTC)</th><th>Raw data</th></tr></thead>
<tbody>{''.join(rows)}</tbody>
</table>
</body>
</html>
"""
    (site / "versions.html").write_text(page, encoding="utf-8", newline="\n")
    print(f"wrote {site / 'versions.html'} ({len(rows)} versions)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
