#!/usr/bin/env python3
"""Render a self-contained HTML benchmark report from tgc-benchmark JSON files.

Usage:
  python3 benchmarks/render_report.py --input artifacts --output site \\
      --commit SHA --run-url URL
"""

from __future__ import annotations

import argparse
import datetime as dt
import html
import json
import sys
from pathlib import Path
from typing import Any

SCHEMA_VERSION = 1

BENCH_ORDER = [
    "responsiveness_stall",
    "single_thread_throughput",
    "parallel_alloc",
]

BENCH_FALLBACK_TITLES = {
    "responsiveness_stall": "Worst main-thread stall while a worker thread allocates and collects",
    "single_thread_throughput": "Single-threaded allocation and collection throughput",
    "parallel_alloc": "Multi-threaded parallel allocation throughput",
}

NOTES = (
    "Timing benchmarks run on native GitHub-hosted runners (Windows, macOS, "
    "Linux) and a FreeBSD 14 VM. Linux armhf and riscv64 are exercised in the "
    "test workflow under QEMU, but they are excluded from this report because "
    "emulation would distort timings. The linux-x86 LDC job runs in a "
    "debian:testing i386 container (linux/386); treat those numbers as "
    "indicative if the host emulates that platform."
)


def parse_args() -> argparse.Namespace:
    p = argparse.ArgumentParser(description="Render tgc benchmark HTML report")
    p.add_argument("--input", required=True, type=Path, help="Directory to walk for JSON results")
    p.add_argument("--output", required=True, type=Path, help="Output directory (index.html + results.json)")
    p.add_argument("--commit", default="", help="Git commit SHA")
    p.add_argument("--run-url", default="", help="CI workflow run URL")
    p.add_argument("--version", default="", help="tgc version this report measures (e.g. v0.2.0)")
    p.add_argument("--versions-href", default="", help="Link to the page listing every version's report")
    return p.parse_args()


def load_results(root: Path) -> list[dict[str, Any]]:
    found: list[dict[str, Any]] = []
    if not root.exists():
        return found
    for path in sorted(root.rglob("*.json")):
        if path.name == "results.json":
            continue
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
            print(f"skip {path}: {exc}", file=sys.stderr)
            continue
        if not isinstance(data, dict) or data.get("schema_version") != SCHEMA_VERSION:
            print(f"skip {path}: not a tgc-benchmark schema v{SCHEMA_VERSION} file", file=sys.stderr)
            continue
        data["_source"] = str(path)
        found.append(data)
    return found


def platform_key(row: dict[str, Any]) -> tuple[str, str, str, str]:
    return (
        str(row.get("os") or ""),
        str(row.get("arch") or ""),
        str(row.get("compiler") or ""),
        "1" if row.get("emulated") else "0",
    )


def platform_label(row: dict[str, Any]) -> str:
    parts = [str(row.get("os") or "?"), str(row.get("arch") or "?"), str(row.get("compiler") or "?")]
    label = " ".join(parts)
    if row.get("emulated"):
        label += " (container/emulated)"
    return label


def fmt_num(value: float | int | None, unit: str) -> str:
    if value is None:
        return "—"
    try:
        x = float(value)
    except (TypeError, ValueError):
        return "—"
    if unit == "ms":
        if abs(x) >= 100:
            return f"{x:.0f} ms"
        if abs(x) >= 10:
            return f"{x:.1f} ms"
        return f"{x:.2f} ms"
    if unit == "allocs_per_sec":
        if abs(x) >= 1_000_000:
            return f"{x / 1_000_000:.2f} M/s"
        if abs(x) >= 1_000:
            return f"{x / 1_000:.1f} k/s"
        return f"{x:.0f}/s"
    return f"{x:.3g}"


def ratio_text(tgc: float | None, cons: float | None, higher_is_better: bool, kind: str = "") -> str:
    if tgc is None or cons is None or tgc <= 0 or cons <= 0:
        return "—"
    if higher_is_better:
        r = tgc / cons
        return f"{r:.2f}× faster" if r >= 1 else f"{1 / r:.2f}× slower"
    r = cons / tgc
    if kind == "responsiveness_stall":
        return f"{r:.2f}× less stall" if r >= 1 else f"{1 / r:.2f}× more stall"
    return f"{r:.2f}× faster" if r >= 1 else f"{1 / r:.2f}× slower"


def median_of(row: dict[str, Any], bench_name: str) -> float | None:
    for bench in row.get("benchmarks") or []:
        if bench.get("name") == bench_name:
            summary = bench.get("summary") or {}
            val = summary.get("median")
            if val is None:
                return None
            return float(val)
    return None


def find_bench(row: dict[str, Any], name: str) -> dict[str, Any] | None:
    for bench in row.get("benchmarks") or []:
        if bench.get("name") == name:
            return bench
    return None


def group_pairs(results: list[dict[str, Any]]) -> list[dict[str, Any]]:
    groups: dict[tuple[str, str, str, str], dict[str, Any]] = {}
    for row in results:
        key = platform_key(row)
        slot = groups.setdefault(
            key,
            {
                "key": key,
                "label": platform_label(row),
                "os": row.get("os"),
                "arch": row.get("arch"),
                "compiler": row.get("compiler"),
                "emulated": bool(row.get("emulated")),
                "tgc": None,
                "conservative": None,
                "meta": row,
            },
        )
        gc = str(row.get("gc") or "")
        if gc == "tgc":
            slot["tgc"] = row
        elif gc == "conservative":
            slot["conservative"] = row
        else:
            slot.setdefault("other", []).append(row)
    OS_ORDER = {"windows": 0, "macos": 1, "linux": 2, "freebsd": 3}
    ARCH_ORDER = {"x64": 0, "x86": 1, "arm64": 2, "arm": 3}
    COMP_ORDER = {"ldc": 0, "dmd": 1}

    def sort_key(g: dict[str, Any]) -> tuple:
        os_, arch, comp, emu = g["key"]
        return (
            OS_ORDER.get(os_, 9),
            ARCH_ORDER.get(arch, 9),
            COMP_ORDER.get(comp, 9),
            emu,
            os_,
            arch,
            comp,
        )

    return sorted(groups.values(), key=sort_key)


def esc(s: Any) -> str:
    return html.escape("" if s is None else str(s), quote=True)


def bar_row(label: str, tgc: float | None, cons: float | None, unit: str, higher_is_better: bool, kind: str = "") -> str:
    values = [v for v in (tgc, cons) if v is not None and v > 0]
    peak = max(values) if values else 1.0
    def bar(val: float | None, kind: str) -> str:
        if val is None:
            return f'<div class="bar-track"><span class="bar missing">no data</span></div>'
        width = max(2.0, min(100.0, (val / peak) * 100.0))
        better = (val >= (cons or val) and higher_is_better) or (val <= (cons if cons is not None else val) and not higher_is_better)
        # Color by collector, not by winner; winner gets a mark in the label.
        return (
            f'<div class="bar-track">'
            f'<span class="bar {kind}" style="width:{width:.1f}%">{esc(fmt_num(val, unit))}</span>'
            f"</div>"
        )
    return (
        f'<div class="bar-pair">'
        f'<div class="bar-label">{esc(label)}</div>'
        f'<div class="bar-lines">'
        f'<div class="bar-line"><span class="who tgc">tgc</span>{bar(tgc, "tgc")}</div>'
        f'<div class="bar-line"><span class="who cons">conservative</span>{bar(cons, "cons")}</div>'
        f"</div>"
        f'<div class="bar-ratio">{esc(ratio_text(tgc, cons, higher_is_better, kind))}</div>'
        f"</div>"
    )


def stats_cells(summary: dict[str, Any] | None, unit: str) -> str:
    if not summary:
        return "<td>—</td><td>—</td><td>—</td><td>—</td>"
    return "".join(
        f"<td>{esc(fmt_num(summary.get(k), unit))}</td>"
        for k in ("median", "min", "max", "p95")
    )


def pass_table(bench: dict[str, Any] | None) -> str:
    if not bench:
        return "<p class='muted'>No passes recorded.</p>"
    passes = bench.get("passes") or []
    if not passes:
        return "<p class='muted'>No passes recorded.</p>"
    # Union of keys across passes, stable order
    preferred = [
        "stall_ms",
        "ticks",
        "worker_collections",
        "wall_ms",
        "allocs_per_sec",
        "allocs",
    ]
    keys: list[str] = []
    seen: set[str] = set()
    for k in preferred:
        if any(k in p for p in passes if isinstance(p, dict)):
            keys.append(k)
            seen.add(k)
    for p in passes:
        if isinstance(p, dict):
            for k in p:
                if k not in seen:
                    keys.append(k)
                    seen.add(k)
    unit_for = {
        "stall_ms": "ms",
        "wall_ms": "ms",
        "allocs_per_sec": "allocs_per_sec",
    }
    head = "<tr><th>Pass</th>" + "".join(f"<th>{esc(k)}</th>" for k in keys) + "</tr>"
    body = []
    for i, p in enumerate(passes, 1):
        cells = [f"<td>{i}</td>"]
        for k in keys:
            val = p.get(k) if isinstance(p, dict) else None
            if k in unit_for and isinstance(val, (int, float)):
                cells.append(f"<td>{esc(fmt_num(val, unit_for[k]))}</td>")
            else:
                cells.append(f"<td>{esc(val)}</td>")
        body.append("<tr>" + "".join(cells) + "</tr>")
    return f'<table class="passes"><thead>{head}</thead><tbody>{"".join(body)}</tbody></table>'


def render_html(pairs: list[dict[str, Any]], meta: dict[str, Any]) -> str:
    generated = meta["generated_at"]
    commit = meta.get("commit") or ""
    run_url = meta.get("run_url") or ""
    n_results = meta.get("n_results") or 0
    short = commit[:7] if commit else ""
    version = meta.get("version") or ""
    versions_href = meta.get("versions_href") or ""
    version_parts = []
    if version:
        version_parts.append(f"<span>Version <code>{esc(version)}</code></span>")
    if versions_href:
        version_parts.append(f'<span><a href="{esc(versions_href)}">All versions</a></span>')
    version_html = "".join(version_parts)

    # Headline cards: stall on a few representative platforms (LDC x64 / arm64)
    headline_jobs = []
    wanted = [
        ("macos", "arm64", "ldc"),
        ("linux", "x64", "ldc"),
        ("windows", "x64", "ldc"),
        ("freebsd", "x64", "ldc"),
    ]
    for os_, arch, comp in wanted:
        for g in pairs:
            if g["os"] == os_ and g["arch"] == arch and g["compiler"] == comp and not g["emulated"]:
                headline_jobs.append(g)
                break

    cards = []
    for g in headline_jobs:
        tgc = median_of(g["tgc"], "responsiveness_stall") if g["tgc"] else None
        cons = median_of(g["conservative"], "responsiveness_stall") if g["conservative"] else None
        cards.append(
            "<article class='card'>"
            f"<h3>{esc(g['label'])}</h3>"
            "<p class='metric-name'>Median worst main-thread stall</p>"
            f"<p class='big'><span class='tgc'>{esc(fmt_num(tgc, 'ms'))}</span>"
            f"<span class='vs'> vs </span>"
            f"<span class='cons'>{esc(fmt_num(cons, 'ms'))}</span></p>"
            f"<p class='ratio'>{esc(ratio_text(tgc, cons, False, 'responsiveness_stall'))}</p>"
            "</article>"
        )

    # Comparison tables per benchmark
    sections = []
    # Discover bench metadata from first available result
    bench_meta: dict[str, dict[str, Any]] = {}
    for g in pairs:
        for row in (g["tgc"], g["conservative"]):
            if not row:
                continue
            for b in row.get("benchmarks") or []:
                name = b.get("name")
                if name and name not in bench_meta:
                    bench_meta[name] = b
    names = [n for n in BENCH_ORDER if n in bench_meta] + [n for n in bench_meta if n not in BENCH_ORDER]

    for name in names:
        info = bench_meta[name]
        title = info.get("title") or BENCH_FALLBACK_TITLES.get(name, name)
        unit = info.get("unit") or ""
        higher = bool(info.get("higher_is_better"))
        rows_html = []
        bars = []
        for g in pairs:
            tgc_b = find_bench(g["tgc"], name) if g["tgc"] else None
            cons_b = find_bench(g["conservative"], name) if g["conservative"] else None
            tgc_s = (tgc_b or {}).get("summary")
            cons_s = (cons_b or {}).get("summary")
            tgc_med = tgc_s.get("median") if tgc_s else None
            cons_med = cons_s.get("median") if cons_s else None
            rows_html.append(
                "<tr>"
                f"<td>{esc(g['label'])}</td>"
                + stats_cells(tgc_s, unit)
                + stats_cells(cons_s, unit)
                + f"<td class='ratio'>{esc(ratio_text(float(tgc_med) if tgc_med is not None else None, float(cons_med) if cons_med is not None else None, higher, name))}</td>"
                + "</tr>"
            )
            bars.append(bar_row(g["label"], float(tgc_med) if tgc_med is not None else None, float(cons_med) if cons_med is not None else None, unit, higher, name))

        # Per-pass details
        details = []
        for g in pairs:
            blocks = []
            for label, row in (("tgc", g["tgc"]), ("conservative", g["conservative"])):
                blocks.append(
                    f"<div class='pass-block'><h4>{esc(label)}</h4>{pass_table(find_bench(row, name) if row else None)}</div>"
                )
            details.append(
                "<details>"
                f"<summary>{esc(g['label'])} — per-pass</summary>"
                f"<div class='pass-grid'>{''.join(blocks)}</div>"
                "</details>"
            )

        direction = "higher is better" if higher else "lower is better"
        sections.append(
            f"<section class='bench' id='{esc(name)}'>"
            f"<h2>{esc(title)}</h2>"
            f"<p class='muted'>Primary unit: {esc(unit or 'value')}. {esc(direction)}.</p>"
            "<div class='table-wrap'><table class='cmp'>"
            "<thead><tr>"
            "<th rowspan='2'>Platform</th>"
            "<th colspan='4'>tgc</th>"
            "<th colspan='4'>conservative</th>"
            "<th rowspan='2'>tgc vs conservative</th>"
            "</tr><tr>"
            "<th>median</th><th>min</th><th>max</th><th>p95</th>"
            "<th>median</th><th>min</th><th>max</th><th>p95</th>"
            "</tr></thead>"
            f"<tbody>{''.join(rows_html)}</tbody>"
            "</table></div>"
            f"<div class='bars'>{''.join(bars)}</div>"
            f"<h3>Per-pass breakdown</h3>{''.join(details)}"
            "</section>"
        )

    # Environment table
    env_rows = []
    for g in pairs:
        row = g["tgc"] or g["conservative"] or {}
        env_rows.append(
            "<tr>"
            f"<td>{esc(g['label'])}</td>"
            f"<td>{esc(row.get('compiler_version'))}</td>"
            f"<td>{esc((row.get('commit') or commit)[:12])}</td>"
            f"<td>{esc(row.get('generated_at'))}</td>"
            f"<td>{esc('yes' if g['emulated'] else 'no')}</td>"
            f"<td>{esc(row.get('job') or '')}</td>"
            "</tr>"
        )

    commit_html = esc(short) if short else "unknown"
    if commit:
        commit_html = (
            f'<a href="https://github.com/dlang-supplemental/tgc/commit/{esc(commit)}">{esc(short)}</a>'
        )
    run_html = f'<a href="{esc(run_url)}">workflow run</a>' if run_url else "local render"

    return f"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>tgc benchmark report</title>
<style>
:root {{
  --ink: #1c1917;
  --muted: #57534e;
  --bg: #f7f4ef;
  --card: #fffdf8;
  --line: #e7e0d6;
  --tgc: #0b6e4f;
  --tgc-bg: #0b6e4f;
  --cons: #9a3412;
  --cons-bg: #9a3412;
  --accent: #1d4e89;
}}
* {{ box-sizing: border-box; }}
html {{ scroll-behavior: smooth; }}
body {{
  margin: 0;
  color: var(--ink);
  background: var(--bg);
  font: 16px/1.5 ui-sans-serif, system-ui, "Segoe UI", sans-serif;
}}
header {{
  background: #1c1917;
  color: #faf7f2;
  padding: 2.2rem 1.25rem 1.8rem;
}}
header, main, footer {{ max-width: none; }}
.wrap {{ max-width: 1100px; margin: 0 auto; padding: 0 1.25rem; }}
header h1 {{ margin: 0 0 0.4rem; font-size: 1.9rem; letter-spacing: -0.02em; }}
header p {{ margin: 0.3rem 0; color: #d6d3d1; }}
header a {{ color: #93c5fd; }}
.meta {{ display: flex; flex-wrap: wrap; gap: 0.4rem 1.2rem; margin-top: 0.8rem; font-size: 0.92rem; }}
.note {{
  background: #fff7ed;
  border: 1px solid #fed7aa;
  color: #7c2d12;
  padding: 0.9rem 1rem;
  border-radius: 8px;
  margin: 1.4rem 0;
}}
.cards {{
  display: grid;
  grid-template-columns: repeat(auto-fit, minmax(220px, 1fr));
  gap: 0.9rem;
  margin: 1.2rem 0 2rem;
}}
.card {{
  background: var(--card);
  border: 1px solid var(--line);
  border-radius: 10px;
  padding: 1rem 1.05rem 0.95rem;
}}
.card h3 {{ margin: 0 0 0.35rem; font-size: 0.95rem; }}
.metric-name {{ margin: 0; color: var(--muted); font-size: 0.85rem; }}
.big {{ margin: 0.4rem 0 0.15rem; font-size: 1.25rem; font-variant-numeric: tabular-nums; }}
.big .tgc {{ color: var(--tgc); font-weight: 700; }}
.big .cons {{ color: var(--cons); font-weight: 700; }}
.big .vs {{ color: var(--muted); font-weight: 400; font-size: 0.95rem; }}
.ratio {{ margin: 0; color: var(--accent); font-weight: 600; }}
h2 {{ margin: 2rem 0 0.4rem; font-size: 1.35rem; }}
h3 {{ margin: 1.3rem 0 0.5rem; font-size: 1.05rem; }}
.muted {{ color: var(--muted); }}
.table-wrap {{ overflow-x: auto; margin: 0.7rem 0 1.2rem; }}
table {{
  border-collapse: collapse;
  width: 100%;
  font-variant-numeric: tabular-nums;
  background: var(--card);
  border: 1px solid var(--line);
}}
th, td {{
  border-bottom: 1px solid var(--line);
  padding: 0.4rem 0.55rem;
  text-align: right;
  font-size: 0.88rem;
}}
th:first-child, td:first-child {{ text-align: left; white-space: nowrap; }}
thead th {{ background: #f3efe8; font-weight: 600; }}
td.ratio {{ text-align: left; color: var(--accent); font-weight: 600; white-space: nowrap; }}
.bars {{ display: flex; flex-direction: column; gap: 0.85rem; margin: 0.6rem 0 1rem; }}
.bar-pair {{
  display: grid;
  grid-template-columns: minmax(10rem, 16rem) 1fr minmax(7rem, 9rem);
  gap: 0.6rem;
  align-items: center;
  background: var(--card);
  border: 1px solid var(--line);
  border-radius: 8px;
  padding: 0.55rem 0.7rem;
}}
.bar-label {{ font-size: 0.88rem; }}
.bar-ratio {{ font-size: 0.85rem; color: var(--accent); font-weight: 600; }}
.bar-line {{ display: flex; align-items: center; gap: 0.45rem; margin: 0.18rem 0; }}
.who {{
  flex: 0 0 7.2rem;
  font-size: 0.75rem;
  text-transform: lowercase;
}}
.who.tgc {{ color: var(--tgc); font-weight: 650; }}
.who.cons {{ color: var(--cons); font-weight: 650; }}
.bar-track {{
  flex: 1;
  background: #f0ebe3;
  border-radius: 4px;
  overflow: hidden;
  min-height: 1.15rem;
}}
.bar {{
  display: block;
  color: white;
  font-size: 0.72rem;
  line-height: 1.15rem;
  padding: 0 0.35rem;
  white-space: nowrap;
  overflow: hidden;
}}
.bar.tgc {{ background: var(--tgc-bg); }}
.bar.cons {{ background: var(--cons-bg); }}
.bar.missing {{ background: transparent; color: var(--muted); }}
details {{
  background: var(--card);
  border: 1px solid var(--line);
  border-radius: 8px;
  padding: 0.35rem 0.7rem;
  margin: 0.35rem 0;
}}
details summary {{ cursor: pointer; font-weight: 600; }}
.pass-grid {{
  display: grid;
  grid-template-columns: repeat(auto-fit, minmax(280px, 1fr));
  gap: 0.8rem;
  margin: 0.6rem 0 0.5rem;
}}
.pass-block h4 {{ margin: 0.2rem 0 0.4rem; }}
footer {{
  margin: 2.5rem 0 2rem;
  color: var(--muted);
  font-size: 0.9rem;
}}
footer a {{ color: var(--accent); }}
@media (max-width: 800px) {{
  .bar-pair {{ grid-template-columns: 1fr; }}
}}
</style>
</head>
<body>
<header>
  <div class="wrap">
    <h1>tgc benchmark report</h1>
    <p>Thread-local GC (<code>tgc</code>) versus druntime's default stop-the-world collector (<code>conservative</code>).</p>
    <div class="meta">
      <span>Commit {commit_html}</span>
      <span>{run_html}</span>
      <span>Generated {esc(generated)}</span>
      <span>{n_results} result files</span>
      <span><a href="results.json">results.json</a></span>
      {version_html}
    </div>
  </div>
</header>
<main class="wrap">
  <p class="note">{esc(NOTES)}</p>
  <h2>Headline: worst main-thread stall</h2>
  <p class="muted">While a worker thread allocates and calls <code>GC.collect()</code>, the main thread ticks with a 1&nbsp;ms sleep and records the worst tick. Lower is better. This is tgc's core advantage over a process-wide stop-the-world collector.</p>
  <div class="cards">{''.join(cards) if cards else '<p class="muted">No headline platforms were present in this run.</p>'}</div>
  {''.join(sections)}
  <section>
    <h2>Environment</h2>
    <div class="table-wrap"><table>
      <thead><tr><th>Platform</th><th>Compiler version</th><th>Commit</th><th>Collected at (UTC)</th><th>Emulated</th><th>Job</th></tr></thead>
      <tbody>{''.join(env_rows)}</tbody>
    </table></div>
  </section>
</main>
<footer class="wrap">
  <p>
    Suite: <code>dub run --config=benchmark</code> in
    <a href="https://github.com/dlang-supplemental/tgc">dlang-supplemental/tgc</a>.
    Each collector is measured with the same binary, 1 warmup pass and 5 timed passes.
    Raw data: <a href="results.json">results.json</a>.
  </p>
</footer>
</body>
</html>
"""


def main() -> int:
    args = parse_args()
    results = load_results(args.input)
    if not results:
        print(f"no benchmark JSON files found under {args.input}", file=sys.stderr)
        return 1

    commit = args.commit or next((r.get("commit") for r in results if r.get("commit")), "")
    generated = dt.datetime.now(dt.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")
    pairs = group_pairs(results)

    payload = {
        "schema_version": SCHEMA_VERSION,
        "generated_at": generated,
        "commit": commit,
        "run_url": args.run_url,
        "version": args.version,
        "notes": [NOTES],
        "results": [{k: v for k, v in r.items() if k != "_source"} for r in results],
    }

    args.output.mkdir(parents=True, exist_ok=True)
    results_path = args.output / "results.json"
    results_path.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")

    html_page = render_html(
        pairs,
        {
            "generated_at": generated,
            "commit": commit,
            "run_url": args.run_url,
            "n_results": len(results),
            "version": args.version,
            "versions_href": args.versions_href,
        },
    )
    index_path = args.output / "index.html"
    index_path.write_text(html_page, encoding="utf-8")
    print(f"wrote {index_path}")
    print(f"wrote {results_path}")
    print(f"platforms: {len(pairs)}  files: {len(results)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
