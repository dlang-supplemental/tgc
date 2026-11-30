#!/usr/bin/env python3
"""Assemble versioned benchmark pages so a new run never overwrites an old one.

Layout of the published site:

  /                 latest report (index.html + results.json), unchanged URLs
  /<version>/       frozen report for each tgc version (e.g. /v0.1.2/)
  /versions.html    list of every version's report
  /versions.json    metadata + per-version summaries for the compare toggle

Reports for earlier versions are committed under benchmarks/history/<version>/
and re-rendered from their results.json so every page gets the same compare
toggle, scale tabs, and release/changelog metadata.
"""

from __future__ import annotations

import argparse
import html
import json
import shutil
import sys
from pathlib import Path

import render_report as rr


def parse_args() -> argparse.Namespace:
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--site", required=True, type=Path, help="Site directory holding the latest report")
    p.add_argument("--history", required=True, type=Path, help="Directory of frozen per-version reports")
    p.add_argument("--current", required=True, help="Version of the latest report, e.g. v0.2.0")
    p.add_argument(
        "--meta",
        type=Path,
        help="Catalog of release/changelog/summary metadata (default: <history>/versions.json)",
    )
    p.add_argument(
        "--update-history",
        action="store_true",
        help="Also rewrite history/<version>/index.html so the repo snapshot matches the site",
    )
    return p.parse_args()


def version_key(name: str) -> tuple:
    parts = []
    for piece in name.lstrip("v").replace("-", ".").split("."):
        parts.append((0, int(piece)) if piece.isdigit() else (1, piece))
    return tuple(parts)


def collect_version_dirs(site: Path, history: Path, current: str) -> dict[str, Path]:
    """Map version id -> results.json parent, preferring the current site copy."""
    found: dict[str, Path] = {}
    if history.exists():
        for src in sorted(history.iterdir()):
            if src.is_dir() and src.name.startswith("v") and (src / "results.json").exists():
                found[src.name] = src
    current_dir = site / current
    if (current_dir / "results.json").exists():
        found[current] = current_dir
    elif (site / "results.json").exists():
        found[current] = site
    return found


def copy_current_results(site: Path, current: str) -> Path:
    current_dir = site / current
    current_dir.mkdir(parents=True, exist_ok=True)
    src = site / "results.json"
    if not src.exists():
        raise FileNotFoundError(f"{src} missing; render the latest report first")
    if src.resolve() != (current_dir / "results.json").resolve():
        shutil.copy2(src, current_dir / "results.json")
    return current_dir


def copy_history_results(site: Path, history: Path, current: str) -> None:
    if not history.exists():
        return
    for src in sorted(history.iterdir()):
        if not src.is_dir() or not src.name.startswith("v") or src.name == current:
            continue
        if not (src / "results.json").exists():
            continue
        dst = site / src.name
        dst.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src / "results.json", dst / "results.json")


def render_versions_html(versions: list[dict], current: str) -> str:
    rows = []
    for entry in versions:
        name = entry["id"]
        latest = " (latest)" if name == current else ""
        tag = entry.get("release_tag") or name
        release_url = entry.get("release_url") or ""
        changelog_url = entry.get("changelog_url") or ""
        if release_url:
            tag_html = f'<a href="{html.escape(release_url, quote=True)}"><code>{html.escape(tag)}</code></a>'
        else:
            tag_html = f"<code>{html.escape(tag)}</code>"
        changelog = (
            f'<a href="{html.escape(changelog_url, quote=True)}">changelog</a>'
            if changelog_url
            else "—"
        )
        summary = html.escape(entry.get("summary") or "")
        commit = (entry.get("commit") or "")[:7]
        generated = entry.get("generated_at") or ""
        tgc_ver = html.escape(entry.get("tgc_label") or entry.get("tgc_version") or name)
        cons_vers = entry.get("conservative_versions") or []
        cons_lab = entry.get("conservative_label") or ""
        if cons_vers:
            cons_html = "<br>".join(f"<code>{html.escape(v)}</code>" for v in cons_vers)
        elif cons_lab:
            cons_html = f"<code>{html.escape(cons_lab)}</code>"
        else:
            cons_html = "<code>conservative (unknown version)</code>"
        rows.append(
            "<tr>"
            f'<td><a href="{html.escape(name)}/">{html.escape(name)}</a>{latest}</td>'
            f"<td><code>{tgc_ver}</code></td>"
            f"<td>{cons_html}</td>"
            f"<td>{tag_html}</td>"
            f"<td>{changelog}</td>"
            f"<td><code>{html.escape(commit)}</code></td>"
            f"<td>{html.escape(generated)}</td>"
            f"<td>{summary}</td>"
            f'<td><a href="{html.escape(name)}/results.json">results.json</a></td>'
            "</tr>"
        )
    css = rr.read_asset("report.css")
    theme_init = rr.read_asset("theme-init.js")
    theme_js = rr.read_asset("theme.js")
    return f"""<!DOCTYPE html>
<html lang="en" data-view-check-page="document">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>tgc benchmark reports by version</title>
<script>
{theme_init}
</script>
<style>
{css}
td:nth-child(8) {{ font-size: 0.92rem; }}
td:nth-child(2), td:nth-child(3) {{ white-space: nowrap; }}
</style>
</head>
<body>
<header>
  <div class="wrap header-inner">
    <div class="header-copy">
      <h1>tgc benchmark reports by version</h1>
      <p>Each version keeps its own report, so a new run never overwrites an earlier one.</p>
    </div>
    {rr.THEME_TOGGLE_HTML}
  </div>
</header>
<main class="wrap">
<p>The <a href="./">latest report</a> is also served at the site root.
Every page can compare itself with another saved version and switch between per-item and section-normalized bar scales.</p>
<div class="table-wrap"><table class="versions-index">
<thead><tr>
  <th>Version</th><th>tgc</th><th>conservative</th><th>Release tag</th><th>Changelog</th><th>Commit</th>
  <th>Generated (UTC)</th><th>What changed</th><th>Raw data</th>
</tr></thead>
<tbody>{''.join(rows)}</tbody>
</table></div>
</main>
<script>
{theme_js}
</script>
</body>
</html>
"""


def main() -> int:
    args = parse_args()
    site: Path = args.site
    if not (site / "index.html").exists() and not (site / "results.json").exists():
        print(f"{site}/index.html or results.json missing; render the latest report first", file=sys.stderr)
        return 1

    current = args.current
    if not current.startswith("v"):
        current = "v" + current.lstrip("v")

    try:
        copy_current_results(site, current)
    except FileNotFoundError as exc:
        print(exc, file=sys.stderr)
        return 1
    copy_history_results(site, args.history, current)
    rr.ensure_version_field(site / "results.json", current)
    rr.ensure_version_field(site / current / "results.json", current)

    meta_path = args.meta or (args.history / "versions.json")
    catalog = rr.load_meta_catalog(meta_path)
    caveats = rr.load_caveats(meta_path)

    sources = collect_version_dirs(site, args.history, current)
    summaries: list[dict] = []
    for name in sorted(sources, key=version_key, reverse=True):
        src = sources[name]
        try:
            bundle = rr.load_bundle(src / "results.json")
        except ValueError as exc:
            print(f"skip {src}: {exc}", file=sys.stderr)
            continue
        if not bundle.get("version"):
            bundle["version"] = name
        rr.ensure_version_field(src / "results.json", name)
        summaries.append(rr.summarize_bundle(bundle, catalog))

    compare_payload = {"schema_version": 1, "versions": summaries, "caveats": caveats}
    (site / "versions.json").write_text(
        json.dumps(compare_payload, indent=2, ensure_ascii=False) + "\n",
        encoding="utf-8",
        newline="\n",
    )

    for name in sorted(sources, key=version_key, reverse=True):
        src_results = (site / name / "results.json") if (site / name / "results.json").exists() else sources[name] / "results.json"
        try:
            bundle = rr.load_bundle(src_results)
        except ValueError:
            continue
        if not bundle.get("version"):
            bundle["version"] = name
        versions_href = "../versions.html"
        data_href = "../versions.json"
        rr.render_from_bundle(
            bundle,
            site / name,
            version=name,
            versions_href=versions_href,
            data_href=data_href,
            catalog=catalog,
            compare=summaries,
            caveats=caveats,
            html_only=True,
        )
        if args.update_history and args.history.exists():
            hist = args.history / name
            if (hist / "results.json").exists():
                rr.ensure_version_field(hist / "results.json", name)
                rr.render_from_bundle(
                    bundle,
                    hist,
                    version=name,
                    versions_href=versions_href,
                    data_href=data_href,
                    catalog=catalog,
                    compare=summaries,
                    caveats=caveats,
                    html_only=True,
                )

    # Site root is the current version, with in-place links.
    current_bundle = rr.load_bundle(site / "results.json")
    if not current_bundle.get("version"):
        current_bundle["version"] = current
    rr.render_from_bundle(
        current_bundle,
        site,
        version=current,
        versions_href="versions.html",
        data_href="versions.json",
        catalog=catalog,
        compare=summaries,
        caveats=caveats,
        html_only=True,
    )

    (site / "versions.html").write_text(
        render_versions_html(summaries, current),
        encoding="utf-8",
        newline="\n",
    )
    print(f"wrote {site / 'versions.html'} ({len(summaries)} versions)")
    print(f"wrote {site / 'versions.json'}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
