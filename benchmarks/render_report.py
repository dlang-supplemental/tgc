#!/usr/bin/env python3
"""Render a self-contained HTML benchmark report from tgc-benchmark JSON files.

Usage:
  python3 benchmarks/render_report.py --input artifacts --output site \\
      --version v0.2.0 --commit SHA --run-url URL
  python3 benchmarks/render_report.py --from-results path/results.json \\
      --output path --version v0.1.2 --html-only
"""

from __future__ import annotations

import argparse
import datetime as dt
import html
import json
import re
import sys
from pathlib import Path
from typing import Any

SCHEMA_VERSION = 1
HERE = Path(__file__).resolve().parent
DEFAULT_REPO = "https://github.com/dlang-supplemental/tgc"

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


def format_tgc_version(version: str | None) -> str:
    """Normalize a tgc version id to the form used in labels, e.g. v0.2.0."""
    v = (version or "").strip()
    if not v:
        return ""
    if re.match(r"(?i)^v\d", v):
        return "v" + v[1:]
    if re.match(r"^\d", v):
        return "v" + v
    return v


def tgc_label(version: str | None) -> str:
    v = format_tgc_version(version)
    return f"tgc {v}" if v else "tgc"


def normalize_compiler_version(raw: str | None, compiler: str | None = None) -> str:
    """Turn compiler --version text into a compact 'LDC 1.42.0 (D 2.112.1)' / 'DMD 2.114.0' label.

    Never invent a frontend/D version that was not present in the recorded string.
    """
    text = (raw or "").strip()
    if not text:
        return ""
    if re.fullmatch(r"LDC\s+\d+(?:\.\d+){1,3}(?:\s+\(D\s+[^)]+\))?", text, re.I) and "the LLVM" not in text:
        m = re.fullmatch(r"LDC\s+(\d+(?:\.\d+){1,3})(?:\s+\(D\s+([^)]+)\))?", text, re.I)
        assert m
        out = f"LDC {m.group(1)}"
        if m.group(2):
            out += f" (D {m.group(2)})"
        return out
    if re.fullmatch(r"DMD\s+\d+(?:\.\d+){1,3}", text, re.I):
        m = re.fullmatch(r"DMD\s+(\d+(?:\.\d+){1,3})", text, re.I)
        assert m
        return f"DMD {m.group(1)}"

    ldc = re.search(r"LDC\s*-\s*the LLVM D compiler\s*\(([^)]+)\)", text, re.I)
    based = re.search(r"based on DMD\s+v?(\d+(?:\.\d+){1,3})", text, re.I)
    dmd = re.search(r"DMD(?:32|64)?(?:\s+D)?\s*Compiler\s+v?(\d+(?:\.\d+){1,3})", text, re.I)
    if ldc:
        ver = ldc.group(1).strip().rstrip(":")
        if based:
            return f"LDC {ver} (D {based.group(1)})"
        return f"LDC {ver}"
    if dmd:
        return f"DMD {dmd.group(1)}"

    frontend = re.search(r"frontend\s+v?(\d+(?:\.\d+)?)", text, re.I)
    if frontend:
        return f"D {frontend.group(1)}"

    bare = re.fullmatch(r"v?(\d+(?:\.\d+){1,3})", text)
    if bare:
        brand = {"ldc": "LDC", "dmd": "DMD", "gdc": "GDC"}.get((compiler or "").lower())
        return f"{brand} {bare.group(1)}" if brand else bare.group(1)

    cleaned = " ".join(text.replace("\r", "\n").split()).rstrip(":")
    return cleaned


def conservative_version_for(row: dict[str, Any] | None) -> str:
    if not row:
        return ""
    return normalize_compiler_version(row.get("compiler_version"), row.get("compiler"))


def conservative_label(row: dict[str, Any] | None) -> str:
    ver = conservative_version_for(row)
    return f"conservative ({ver})" if ver else "conservative (unknown version)"


def unique_conservative_versions(pairs: list[dict[str, Any]]) -> list[str]:
    seen: list[str] = []
    for g in pairs:
        row = g.get("conservative") or g.get("tgc") or g.get("meta") or {}
        ver = conservative_version_for(row) or "unknown version"
        if ver not in seen:
            seen.append(ver)

    def sort_key(v: str) -> tuple:
        if v.startswith("DMD"):
            return (0, v)
        if v.startswith("LDC"):
            return (1, v)
        if v.startswith("GDC"):
            return (2, v)
        return (3, v)

    return sorted(seen, key=sort_key)


def conservative_legend(versions: list[str]) -> str:
    if not versions:
        return "conservative (unknown version)"
    return "conservative (" + ", ".join(versions) + ")"


def who_span(kind_cls: str, name: str, version: str = "") -> str:
    extra = f'<span class="who-ver">{esc(version)}</span>' if version else ""
    return f'<span class="who {kind_cls}">{esc(name)}{extra}</span>'


def promote_parallel_alloc_throughput(row: dict[str, Any]) -> dict[str, Any]:
    """If an older result stored parallel_alloc wall time as primary, promote allocs/s.

    Applied in memory at load/render time so frozen history JSON is left unchanged.
    """
    for bench in row.get("benchmarks") or []:
        if not isinstance(bench, dict) or bench.get("name") != "parallel_alloc":
            continue
        if bench.get("unit") == "allocs_per_sec" and bench.get("higher_is_better"):
            continue
        rate = bench.get("allocs_per_sec_summary")
        if bench.get("unit") == "ms" and isinstance(rate, dict):
            wall = bench.get("summary")
            bench["unit"] = "allocs_per_sec"
            bench["higher_is_better"] = True
            bench["secondary_unit"] = "ms"
            bench["summary"] = rate
            if isinstance(wall, dict):
                bench["wall_ms_summary"] = wall
    return row



def parse_args() -> argparse.Namespace:
    p = argparse.ArgumentParser(description="Render tgc benchmark HTML report")
    p.add_argument("--input", type=Path, help="Directory to walk for per-job JSON results")
    p.add_argument("--from-results", type=Path, help="Merged results.json bundle to re-render")
    p.add_argument("--output", required=True, type=Path, help="Output directory (index.html + results.json)")
    p.add_argument("--commit", default="", help="Git commit SHA")
    p.add_argument("--run-url", default="", help="CI workflow run URL")
    p.add_argument("--version", default="", help="tgc version this report measures (e.g. v0.2.0)")
    p.add_argument("--versions-href", default="", help="Link to the page listing every version's report")
    p.add_argument("--data-href", default="", help="Relative href to the published versions.json index")
    p.add_argument("--meta", type=Path, help="versions.json catalog with release/changelog/summary metadata")
    p.add_argument(
        "--compare-data",
        type=Path,
        help="JSON file of other versions' summaries to embed for the compare toggle",
    )
    p.add_argument(
        "--html-only",
        action="store_true",
        help="Write index.html without rewriting results.json",
    )
    return p.parse_args()


def load_json(path: Path) -> dict[str, Any] | None:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
        print(f"skip {path}: {exc}", file=sys.stderr)
        return None
    return data if isinstance(data, dict) else None


def is_job_result(data: dict[str, Any]) -> bool:
    return data.get("schema_version") == SCHEMA_VERSION and isinstance(data.get("benchmarks"), list) and "gc" in data


def is_bundle(data: dict[str, Any]) -> bool:
    return data.get("schema_version") == SCHEMA_VERSION and isinstance(data.get("results"), list)


def load_results(root: Path) -> list[dict[str, Any]]:
    found: list[dict[str, Any]] = []
    if not root.exists():
        return found
    for path in sorted(root.rglob("*.json")):
        if path.name in {"versions.json", "versions-data.json"}:
            continue
        data = load_json(path)
        if data is None:
            continue
        if is_bundle(data) and path.name == "results.json":
            # Prefer per-job files when both exist; bundles are loaded via --from-results.
            continue
        if not is_job_result(data):
            print(f"skip {path}: not a tgc-benchmark schema v{SCHEMA_VERSION} file", file=sys.stderr)
            continue
        data["_source"] = str(path)
        promote_parallel_alloc_throughput(data)
        found.append(data)
    return found


def load_bundle(path: Path) -> dict[str, Any]:
    data = load_json(path)
    if data is None or not is_bundle(data):
        raise ValueError(f"{path} is not a merged tgc results.json bundle")
    results = []
    for row in data["results"]:
        if isinstance(row, dict) and is_job_result(row):
            promote_parallel_alloc_throughput(row)
            results.append(row)
    data = dict(data)
    data["results"] = results
    return data


def load_meta_catalog(path: Path | None) -> dict[str, dict[str, Any]]:
    if path is None:
        return {}
    path = Path(path)
    if not path.exists():
        return {}
    data = load_json(path)
    if not data:
        return {}
    catalog: dict[str, dict[str, Any]] = {}
    for entry in data.get("versions") or []:
        if isinstance(entry, dict) and entry.get("id"):
            catalog[str(entry["id"])] = entry
    return catalog



def load_caveats(path: Path | None) -> list[dict[str, Any]]:
    if path is None:
        return []
    path = Path(path)
    if not path.exists():
        return []
    data = load_json(path)
    if not data:
        return []
    return [c for c in (data.get("caveats") or []) if isinstance(c, dict) and c.get("id")]


def version_tuple(name: str) -> tuple:
    parts = []
    for piece in name.lstrip("vV").replace("-", ".").split("."):
        parts.append((0, int(piece)) if piece.isdigit() else (1, piece))
    return tuple(parts)


def caveat_applies(caveat: dict[str, Any], version: str, bench: str | None = None, collector: str | None = None) -> bool:
    benches = caveat.get("benchmarks") or []
    if bench and benches and bench not in benches:
        return False
    collectors = caveat.get("collectors") or []
    if collector and collectors and collector not in collectors:
        return False
    ids = caveat.get("applies_to_versions") or []
    if ids:
        return version in ids
    since = str(caveat.get("since_version") or "")
    until = str(caveat.get("until_version") or "")
    if since:
        if not version or version_tuple(version) < version_tuple(since):
            return False
    if until:
        if version and version_tuple(version) >= version_tuple(until):
            return False
    return True


def caveats_for(
    caveats: list[dict[str, Any]],
    version: str,
    bench: str | None = None,
    collector: str | None = None,
) -> list[dict[str, Any]]:
    return [c for c in caveats if caveat_applies(c, version, bench, collector)]


def caveat_banner(caveats: list[dict[str, Any]]) -> str:
    if not caveats:
        return ""
    blocks = []
    for c in caveats:
        pills = []
        badge = c.get("badge") or "Caveat"
        title = c.get("title") or ""
        pills.append(f'<span class="caveat-pill">{esc(badge)}</span>')
        if title and title != badge:
            pills.append(f'<span class="caveat-pill">{esc(title)}</span>')
        summary = c.get("summary") or title
        detail = c.get("detail") or ""
        blocks.append(
            '<aside class="caveat" aria-label="Measurement caveat">'
            f'<p class="caveat-pills">{"".join(pills)}</p>'
            + (f"<p><strong>{esc(summary)}</strong></p>" if summary else "")
            + (f"<p>{esc(detail)}</p>" if detail else "")
            + "</aside>"
        )
    return "".join(blocks)


def caveat_heading_pills(caveats: list[dict[str, Any]]) -> str:
    if not caveats:
        return ""
    parts = []
    for c in caveats:
        badge = c.get("badge") or "Caveat"
        parts.append(f'<span class="caveat-pill">{esc(badge)}</span>')
        title = c.get("title") or ""
        if title and title != badge:
            parts.append(f'<span class="caveat-pill">{esc(title)}</span>')
    return "".join(parts)


def default_meta(version: str) -> dict[str, Any]:
    if not version:
        return {}
    tag = version if version.startswith("v") else f"v{version}"
    return {
        "id": tag,
        "release_tag": tag,
        "release_url": f"{DEFAULT_REPO}/releases/tag/{tag}",
        "changelog_url": f"{DEFAULT_REPO}/blob/main/CHANGELOG.adoc#changelog-{tag}",
        "summary": "",
    }


def meta_for(version: str, catalog: dict[str, dict[str, Any]]) -> dict[str, Any]:
    base = default_meta(version)
    if version in catalog:
        merged = dict(base)
        merged.update({k: v for k, v in catalog[version].items() if v or k == "summary"})
        return merged
    return base


def platform_key(row: dict[str, Any]) -> tuple[str, str, str, str]:
    return (
        str(row.get("os") or ""),
        str(row.get("arch") or ""),
        str(row.get("compiler") or ""),
        "1" if row.get("emulated") else "0",
    )


def platform_id(row: dict[str, Any]) -> str:
    return "|".join(platform_key(row))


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
                "id": platform_id(row),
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


def bar_row(
    label: str,
    tgc: float | None,
    cons: float | None,
    unit: str,
    higher_is_better: bool,
    kind: str = "",
    tgc_caveat: bool = False,
    tgc_name: str = "tgc",
    tgc_version: str = "",
    cons_name: str = "conservative",
    cons_version: str = "",
) -> str:
    values = [v for v in (tgc, cons) if v is not None and v > 0]
    peak = max(values) if values else 1.0

    def bar(val: float | None, kind_cls: str) -> str:
        if val is None:
            return (
                '<div class="bar-track"><span class="bar missing"></span></div>'
                '<span class="bar-value muted">no data</span>'
            )
        width = max(2.0, min(100.0, (val / peak) * 100.0))
        extra = " caveat" if "tgc" in kind_cls and tgc_caveat else ""
        return (
            '<div class="bar-track">'
            f'<span class="bar {kind_cls}{extra}" style="width:{width:.1f}%"></span>'
            "</div>"
            f'<span class="bar-value">{esc(fmt_num(val, unit))}</span>'
        )

    def line(kind_cls: str, name: str, version: str, val: float | None, ratio: str) -> str:
        return (
            '<div class="bar-line">'
            f"{who_span(kind_cls, name, version)}"
            f"{bar(val, kind_cls)}"
            f'<div class="bar-ratio">{esc(ratio) if ratio else ""}</div>'
            "</div>"
        )

    pair_cls = "bar-pair caveat" if tgc_caveat else "bar-pair"
    tgc_ratio = ratio_text(tgc, cons, higher_is_better, kind)
    if tgc_ratio == "—":
        tgc_ratio = ""
    return (
        f'<div class="{pair_cls}">'
        f'<div class="bar-label">{esc(label)}</div>'
        f'<div class="bar-lines">'
        f'{line("tgc", tgc_name, tgc_version, tgc, tgc_ratio)}'
        f'{line("cons", cons_name, cons_version, cons, "")}'
        f"</div>"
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


def side_summary(row: dict[str, Any] | None) -> dict[str, Any]:
    out: dict[str, Any] = {}
    if not row:
        return out
    for bench in row.get("benchmarks") or []:
        name = bench.get("name")
        if not name:
            continue
        out[name] = {
            "unit": bench.get("unit") or "",
            "higher_is_better": bool(bench.get("higher_is_better")),
            "summary": bench.get("summary") or {},
        }
    return out


def report_platforms(pairs: list[dict[str, Any]], version: str = "") -> list[dict[str, Any]]:
    platforms = []
    tgc_ver = format_tgc_version(version)
    for g in pairs:
        cons_row = g.get("conservative") or g.get("tgc") or {}
        platforms.append(
            {
                "id": g["id"],
                "label": g["label"],
                "tgc_version": tgc_ver,
                "tgc_label": tgc_label(version),
                "conservative_version": conservative_version_for(cons_row) or "unknown version",
                "conservative_label": conservative_label(cons_row),
                "tgc": side_summary(g["tgc"]),
                "conservative": side_summary(g["conservative"]),
            }
        )
    return platforms


def bench_list(pairs: list[dict[str, Any]]) -> list[dict[str, Any]]:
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
    out = []
    for name in names:
        info = bench_meta[name]
        out.append(
            {
                "name": name,
                "title": info.get("title") or BENCH_FALLBACK_TITLES.get(name, name),
                "unit": info.get("unit") or "",
                "higher_is_better": bool(info.get("higher_is_better")),
            }
        )
    return out


def summarize_bundle(bundle: dict[str, Any], catalog: dict[str, dict[str, Any]]) -> dict[str, Any]:
    version = str(bundle.get("version") or "")
    pairs = group_pairs(list(bundle.get("results") or []))
    meta = meta_for(version, catalog)
    cons_vers = unique_conservative_versions(pairs)
    return {
        "id": version or meta.get("id") or "",
        "release_tag": meta.get("release_tag") or version,
        "release_url": meta.get("release_url") or "",
        "changelog_url": meta.get("changelog_url") or "",
        "summary": meta.get("summary") or "",
        "commit": bundle.get("commit") or "",
        "generated_at": bundle.get("generated_at") or "",
        "run_url": bundle.get("run_url") or "",
        "tgc_version": format_tgc_version(version) or version,
        "tgc_label": tgc_label(version),
        "conservative_versions": cons_vers,
        "conservative_label": conservative_legend(cons_vers),
        "benches": bench_list(pairs),
        "platforms": report_platforms(pairs, version),
    }


def load_compare_data(path: Path | None) -> list[dict[str, Any]]:
    if path is None or not path.exists():
        return []
    data = load_json(path)
    if not data:
        return []
    if isinstance(data.get("versions"), list):
        return [v for v in data["versions"] if isinstance(v, dict) and v.get("id") and v.get("platforms")]
    if isinstance(data.get("compare"), list):
        return [v for v in data["compare"] if isinstance(v, dict) and v.get("id")]
    return []



THEME_TOGGLE_HTML = """<button type="button" class="theme-toggle" id="theme-toggle" aria-pressed="false" aria-label="Switch to dark theme" title="Switch to dark theme">
  <svg class="theme-icon theme-icon-sun" viewBox="0 0 24 24" aria-hidden="true" focusable="false">
    <circle cx="12" cy="12" r="4" fill="none" stroke="currentColor" stroke-width="2"/>
    <path d="M12 3v2M12 19v2M3 12h2M19 12h2M5.6 5.6l1.4 1.4M17 17l1.4 1.4M5.6 18.4 7 17M17 7l1.4-1.4" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"/>
  </svg>
  <svg class="theme-icon theme-icon-moon" viewBox="0 0 24 24" aria-hidden="true" focusable="false">
    <path d="M21 14.5A8.5 8.5 0 0 1 9.5 3 7 7 0 1 0 21 14.5z" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/>
  </svg>
</button>
"""


def read_asset(name: str) -> str:
    path = HERE / name
    if not path.exists():
        raise FileNotFoundError(f"missing {path}; keep {name} next to render_report.py")
    return path.read_text(encoding="utf-8")


def json_for_script(payload: Any) -> str:
    text = json.dumps(payload, ensure_ascii=False, separators=(",", ":"))
    return text.replace("<", "\\u003c").replace(">", "\\u003e").replace("&", "\\u0026")


def ensure_version_field(path: Path, version: str) -> None:
    """Insert a version field into an existing results.json without rewriting numbers."""
    if not version or not path.exists():
        return
    text = path.read_text(encoding="utf-8")
    if re.search(r'"version"\s*:', text[:800]):
        return
    updated, n = re.subn(
        r'("schema_version"\s*:\s*1,)(\s*)',
        rf'\1\2"version": {json.dumps(version)},\2',
        text,
        count=1,
    )
    if n:
        path.write_text(updated, encoding="utf-8", newline="\n")


def render_html(
    pairs: list[dict[str, Any]],
    meta: dict[str, Any],
    *,
    report_data: dict[str, Any] | None = None,
) -> str:
    generated = meta["generated_at"]
    commit = meta.get("commit") or ""
    run_url = meta.get("run_url") or ""
    n_results = meta.get("n_results") or 0
    short = commit[:7] if commit else ""
    version = meta.get("version") or ""
    versions_href = meta.get("versions_href") or ""
    version_meta = meta.get("version_meta") or default_meta(version)
    tgc_lab = tgc_label(version)
    tgc_ver = format_tgc_version(version)
    cons_vers = unique_conservative_versions(pairs)
    cons_lab = conservative_legend(cons_vers)
    css = read_asset("report.css")
    js = read_asset("report.js")
    theme_init = read_asset("theme-init.js")
    theme_js = read_asset("theme.js")

    version_parts = []
    if version:
        release_url = version_meta.get("release_url") or default_meta(version).get("release_url")
        if release_url:
            version_parts.append(
                f'<span>Release <a href="{esc(release_url)}"><code>{esc(version)}</code></a></span>'
            )
        else:
            version_parts.append(f"<span>Version <code>{esc(version)}</code></span>")
    changelog_url = version_meta.get("changelog_url") or ""
    if changelog_url:
        version_parts.append(f'<span><a href="{esc(changelog_url)}">Changelog</a></span>')
    if versions_href:
        version_parts.append(f'<span><a href="{esc(versions_href)}">All versions</a></span>')
    version_html = "".join(version_parts)

    summary = (version_meta.get("summary") or "").strip()
    if version or summary or changelog_url or version_meta.get("release_url"):
        links = []
        if version and version_meta.get("release_url"):
            links.append(
                f'<a href="{esc(version_meta["release_url"])}">Release {esc(version)}</a>'
            )
        elif version:
            links.append(f"Release <code>{esc(version)}</code>")
        if changelog_url:
            links.append(f'<a href="{esc(changelog_url)}">Changelog entry</a>')
        links_html = " · ".join(links)
        summary_html = f'<p class="summary">{esc(summary)}</p>' if summary else ""
        callout_html = (
            f'<aside class="callout" aria-label="What changed in this version">'
            f'<p class="callout-links">{links_html}</p>'
            f"{summary_html}"
            "</aside>"
        )
    else:
        callout_html = ""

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
        cons_row = g.get("conservative") or g.get("tgc") or {}
        stall_ratio = ratio_text(tgc, cons, False, "responsiveness_stall")
        if stall_ratio == "—":
            stall_ratio = ""
        cards.append(
            f"<article class='card' data-card-platform='{esc(g['id'])}'>"
            f"<h3>{esc(g['label'])}</h3>"
            "<p class='metric-name'>Median worst main-thread stall</p>"
            "<div class='card-metrics'>"
            "<div class='card-line'>"
            f"{who_span('tgc', 'tgc', tgc_ver)}"
            f"<span class='big tgc'>{esc(fmt_num(tgc, 'ms'))}</span>"
            f"<span class='ratio'>{esc(stall_ratio)}</span>"
            "</div>"
            "<div class='card-line'>"
            f"{who_span('cons', 'conservative', conservative_version_for(cons_row) or 'unknown version')}"
            f"<span class='big cons'>{esc(fmt_num(cons, 'ms'))}</span>"
            "<span class='ratio'></span>"
            "</div>"
            "</div>"
            "<div class='card-compare compare-only'></div>"
            "</article>"
        )

    sections = []
    benches = bench_list(pairs)
    names = [b["name"] for b in benches]
    bench_meta = {b["name"]: b for b in benches}

    for name in names:
        info = bench_meta[name]
        title = info.get("title") or name
        unit = info.get("unit") or ""
        higher = bool(info.get("higher_is_better"))
        applied = caveats_for(meta.get("caveats") or [], version, name, "tgc")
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
                + (
                    f"<td class='compare-col' data-platform='{esc(g['id'])}' "
                    f"data-bench='{esc(name)}' data-unit='{esc(unit)}' "
                    f"data-higher='{1 if higher else 0}'>—</td>"
                )
                + "</tr>"
            )
            cons_row = g.get("conservative") or g.get("tgc") or {}
            bars.append(
                bar_row(
                    g["label"],
                    float(tgc_med) if tgc_med is not None else None,
                    float(cons_med) if cons_med is not None else None,
                    unit,
                    higher,
                    name,
                    tgc_caveat=bool(applied),
                    tgc_name="tgc",
                    tgc_version=tgc_ver,
                    cons_name="conservative",
                    cons_version=conservative_version_for(cons_row) or "unknown version",
                )
            )

        details = []
        for g in pairs:
            blocks = []
            cons_row = g.get("conservative") or g.get("tgc") or {}
            for label, row in ((tgc_lab, g["tgc"]), (conservative_label(cons_row), g["conservative"])):
                blocks.append(
                    f"<div class='pass-block'><h4>{esc(label)}</h4><div class='table-wrap'>{pass_table(find_bench(row, name) if row else None)}</div></div>"
                )
            details.append(
                "<details>"
                f"<summary>{esc(g['label'])} — per-pass</summary>"
                f"<div class='pass-grid'>{''.join(blocks)}</div>"
                "</details>"
            )

        direction = "higher is better" if higher else "lower is better"
        section_cls = "bench caveat" if applied else "bench"
        sections.append(
            f"<section class='{section_cls}' id='{esc(name)}' data-bench='{esc(name)}' data-unit='{esc(unit)}'>"
            f"<h2>{esc(title)}{caveat_heading_pills(applied)}</h2>"
            f"{caveat_banner(applied)}"
            f"<p class='muted'>Primary unit: {esc(unit or 'value')}. {esc(direction)}. "
            "Numbers stay in their natural units; use the scale tabs to change only the bar widths.</p>"
            "<div class='table-wrap'><table class='cmp'>"
            "<thead><tr>"
            "<th rowspan='2'>Platform</th>"
            f"<th colspan='4'>{esc(tgc_lab)}</th>"
            "<th colspan='4'>conservative</th>"
            "<th rowspan='2' class='ratio'>tgc vs conservative</th>"
            "<th rowspan='2' class='compare-col'>tgc vs <span class='compare-ver-label'>other version</span></th>"
            "</tr><tr>"
            "<th>median</th><th>min</th><th>max</th><th>p95</th>"
            "<th>median</th><th>min</th><th>max</th><th>p95</th>"
            "</tr></thead>"
            f"<tbody>{''.join(rows_html)}</tbody>"
            "</table></div>"
            f"<div class='bars' data-bench='{esc(name)}'>{''.join(bars)}</div>"
            f"<h3>Per-pass breakdown</h3>{''.join(details)}"
            "</section>"
        )

    env_rows = []
    for g in pairs:
        row = g["tgc"] or g["conservative"] or {}
        env_rows.append(
            "<tr>"
            f"<td>{esc(g['label'])}</td>"
            f"<td>{esc(normalize_compiler_version(row.get('compiler_version'), row.get('compiler')) or row.get('compiler_version') or 'unknown version')}</td>"
            f"<td>{esc((row.get('commit') or commit)[:12])}</td>"
            f"<td>{esc(row.get('generated_at'))}</td>"
            f"<td>{esc('yes' if g['emulated'] else 'no')}</td>"
            f"<td>{esc(row.get('job') or '')}</td>"
            "</tr>"
        )

    commit_html = esc(short) if short else "unknown"
    if commit:
        commit_html = (
            f'<a href="{DEFAULT_REPO}/commit/{esc(commit)}">{esc(short)}</a>'
        )
    run_html = f'<a href="{esc(run_url)}">workflow run</a>' if run_url else "local render"
    page_title = f"tgc benchmark report — {version}" if version else "tgc benchmark report"
    payload = report_data or {}
    payload_json = json_for_script(payload)

    return f"""<!DOCTYPE html>
<html lang="en" data-view-check-page="document">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{esc(page_title)}</title>
<script>
{theme_init}
</script>
<style>
{css}
</style>
</head>
<body>
<header>
  <div class="wrap header-inner">
    <div class="header-copy">
    <h1>tgc benchmark report</h1>
    <p>Thread-local GC (<code>{esc(tgc_lab)}</code>) versus druntime's default stop-the-world collector (<code>{esc(cons_lab)}</code>).</p>
    <div class="meta">
      <span>Commit {commit_html}</span>
      <span>{run_html}</span>
      <span>Generated {esc(generated)}</span>
      <span>{n_results} result files</span>
      <span><a href="results.json">results.json</a></span>
      {version_html}
    </div>
    </div>
    {THEME_TOGGLE_HTML}
  </div>
</header>
<div class="controls" role="region" aria-label="Chart scale and version comparison">
  <div class="wrap controls-inner">
    <div class="scale-tabs" role="tablist" aria-label="Bar chart scale">
      <button type="button" role="tab" id="scale-item" aria-selected="true">Per-item scale</button>
      <button type="button" role="tab" id="scale-section" aria-selected="false">Section-normalized scale</button>
    </div>
    <div class="compare-controls">
      <label class="compare-toggle" id="compare-toggle-label">
        <input type="checkbox" id="compare-toggle" role="switch" aria-checked="false" aria-describedby="compare-unavailable-tip">
        <span>Compare with</span>
      </label>
      <select id="compare-version" aria-label="Comparison version" aria-describedby="compare-unavailable-tip">
        <option value="">No other versions</option>
      </select>
      <span id="compare-unavailable-tip" class="compare-tip" role="tooltip">No other saved versions are available to compare.</span>
      <span id="compare-status" class="compare-status" role="status" hidden></span>
      <span class="compare-hint">When on, the other version's tgc bars are added. Multipliers on every tgc row are versus this report's conservative baseline.</span>
    </div>
  </div>
</div>
<main class="wrap">
  {callout_html}
  <p class="note">{esc(NOTES)}</p>
  <p class="series-legend" aria-label="Series colors">
    <span><span class="swatch tgc"></span>{esc(tgc_lab)}</span>
    <span><span class="swatch cons"></span>{esc(cons_lab)}</span>
    <span class="compare-only"><span class="swatch cmp"></span>tgc <span class="compare-ver-label">compare version</span></span>
  </p>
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
    <a href="{DEFAULT_REPO}">dlang-supplemental/tgc</a>.
    Each collector is measured with the same binary, 1 warmup pass and 5 timed passes.
    Raw data: <a href="results.json">results.json</a>.
  </p>
</footer>
<script type="application/json" id="tgc-report-data">{payload_json}</script>
<script>
{theme_js}
</script>
<script>
{js}
</script>
</body>
</html>
"""


def write_report(
    *,
    pairs: list[dict[str, Any]],
    output: Path,
    generated_at: str,
    commit: str,
    run_url: str,
    version: str,
    versions_href: str,
    data_href: str,
    n_results: int,
    catalog: dict[str, dict[str, Any]],
    compare: list[dict[str, Any]],
    caveats: list[dict[str, Any]] | None = None,
    results_payload: dict[str, Any] | None = None,
    html_only: bool = False,
) -> Path:
    version_meta = meta_for(version, catalog)
    caveat_list = list(caveats or [])
    cons_vers = unique_conservative_versions(pairs)
    report_data = {
        "version": version,
        "versionsHref": versions_href,
        "dataHref": data_href,
        "meta": version_meta,
        "tgc_version": format_tgc_version(version) or version,
        "tgc_label": tgc_label(version),
        "conservative_versions": cons_vers,
        "conservative_label": conservative_legend(cons_vers),
        "benches": bench_list(pairs),
        "platforms": report_platforms(pairs, version),
        "compare": [c for c in compare if c.get("id") and c.get("id") != version and c.get("platforms")],
        "caveats": caveat_list,
    }
    output.mkdir(parents=True, exist_ok=True)
    if results_payload is not None and not html_only:
        if version and not results_payload.get("version"):
            results_payload = dict(results_payload)
            results_payload["version"] = version
        (output / "results.json").write_text(
            json.dumps(results_payload, indent=2) + "\n",
            encoding="utf-8",
            newline="\n",
        )
    elif version:
        ensure_version_field(output / "results.json", version)

    html_page = render_html(
        pairs,
        {
            "generated_at": generated_at,
            "commit": commit,
            "run_url": run_url,
            "n_results": n_results,
            "version": version,
            "versions_href": versions_href,
            "version_meta": version_meta,
            "caveats": caveat_list,
        },
        report_data=report_data,
    )
    index_path = output / "index.html"
    index_path.write_text(html_page, encoding="utf-8", newline="\n")
    return index_path


def render_from_bundle(
    bundle: dict[str, Any],
    output: Path,
    *,
    version: str = "",
    versions_href: str = "",
    data_href: str = "",
    catalog: dict[str, dict[str, Any]] | None = None,
    compare: list[dict[str, Any]] | None = None,
    caveats: list[dict[str, Any]] | None = None,
    html_only: bool = True,
) -> Path:
    results = list(bundle.get("results") or [])
    pairs = group_pairs(results)
    version = version or str(bundle.get("version") or "")
    return write_report(
        pairs=pairs,
        output=output,
        generated_at=str(bundle.get("generated_at") or ""),
        commit=str(bundle.get("commit") or ""),
        run_url=str(bundle.get("run_url") or ""),
        version=version,
        versions_href=versions_href,
        data_href=data_href,
        n_results=len(results),
        catalog=catalog or {},
        compare=compare or [],
        caveats=caveats or [],
        results_payload=None if html_only else bundle,
        html_only=html_only,
    )


def main() -> int:
    args = parse_args()
    catalog = load_meta_catalog(args.meta)
    caveats = load_caveats(args.meta)
    compare = load_compare_data(args.compare_data)

    if args.from_results:
        bundle = load_bundle(args.from_results)
        version = args.version or str(bundle.get("version") or "")
        index_path = render_from_bundle(
            bundle,
            args.output,
            version=version,
            versions_href=args.versions_href,
            data_href=args.data_href,
            catalog=catalog,
            compare=compare,
            caveats=caveats,
            html_only=args.html_only,
        )
        print(f"wrote {index_path}")
        if not args.html_only:
            print(f"wrote {args.output / 'results.json'}")
        print(f"platforms: {len(group_pairs(list(bundle.get('results') or [])))}  files: {len(bundle.get('results') or [])}")
        return 0

    if not args.input:
        print("either --input or --from-results is required", file=sys.stderr)
        return 1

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
    index_path = write_report(
        pairs=pairs,
        output=args.output,
        generated_at=generated,
        commit=commit or "",
        run_url=args.run_url,
        version=args.version,
        versions_href=args.versions_href,
        data_href=args.data_href,
        n_results=len(results),
        catalog=catalog,
        compare=compare,
        caveats=caveats,
        results_payload=payload,
        html_only=args.html_only,
    )
    print(f"wrote {index_path}")
    if not args.html_only:
        print(f"wrote {args.output / 'results.json'}")
    print(f"platforms: {len(pairs)}  files: {len(results)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
