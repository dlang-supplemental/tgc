import type { BenchSideResult, Caveat, PlatformData, VersionSummary } from "./types"

export function formatTgcVersion(version: string | undefined | null): string {
  const v = String(version ?? "").trim()
  if (!v) return ""
  if (/^v\d/i.test(v)) return "v" + v.slice(1)
  if (/^\d/.test(v)) return "v" + v
  return v
}

export function fmtNum(value: number | string | null | undefined, unit: string): string {
  if (value === null || value === undefined || value === "") return "—"
  const x = Number(value)
  if (!Number.isFinite(x)) return "—"
  if (unit === "ms") {
    if (Math.abs(x) >= 100) return `${x.toFixed(0)} ms`
    if (Math.abs(x) >= 10) return `${x.toFixed(1)} ms`
    return `${x.toFixed(2)} ms`
  }
  if (unit === "allocs_per_sec") {
    if (Math.abs(x) >= 1_000_000) return `${(x / 1_000_000).toFixed(2)} M/s`
    if (Math.abs(x) >= 1_000) return `${(x / 1_000).toFixed(1)} k/s`
    return `${x.toFixed(0)}/s`
  }
  return x.toPrecision(3)
}

export function formatTimes(r: number): string {
  if (r >= 100) return r.toFixed(0)
  if (r >= 10) return r.toFixed(1)
  return r.toFixed(2)
}

export function formatPct(pct: number): string {
  const sign = pct > 0 ? "+" : ""
  if (Math.abs(pct) >= 100) return `${sign}${pct.toFixed(0)}%`
  return `${sign}${pct.toFixed(1)}%`
}

export function ratioText(
  tgc: number | null | undefined,
  cons: number | null | undefined,
  higherIsBetter: boolean,
  kind = ""
): string {
  if (tgc == null || cons == null || tgc <= 0 || cons <= 0) return "—"
  const r = higherIsBetter ? tgc / cons : cons / tgc
  const better = r >= 1
  const shown = better ? r : 1 / r
  const suffix =
    kind === "responsiveness_stall"
      ? better
        ? "× less stall"
        : "× more stall"
      : better
        ? "× faster"
        : "× slower"
  return `${formatTimes(shown)}${suffix}`
}

export interface DeltaInfo {
  times: string
  percent: string
  improved: boolean
}

export function deltaParts(
  current: number | null | undefined,
  other: number | null | undefined,
  higherIsBetter: boolean
): DeltaInfo | null {
  if (
    current == null ||
    other == null ||
    other === 0 ||
    !Number.isFinite(current) ||
    !Number.isFinite(other)
  ) {
    return null
  }
  const pct = ((current - other) / other) * 100
  if (higherIsBetter) {
    const r = current / other
    const improved = r >= 1
    return {
      times: `${formatTimes(improved ? r : other / current)}${improved ? "× faster" : "× slower"}`,
      percent: formatPct(pct),
      improved
    }
  }
  if (current <= 0) return null
  const r2 = other / current
  const improved = r2 >= 1
  return {
    times: `${formatTimes(improved ? r2 : current / other)}${improved ? "× faster" : "× slower"}`,
    percent: formatPct(pct),
    improved
  }
}

export function medianOf(
  side: Record<string, BenchSideResult> | undefined | null,
  bench: string
): number | null {
  const v = side?.[bench]?.summary?.median
  if (v === null || v === undefined) return null
  const n = Number(v)
  return Number.isFinite(n) ? n : null
}

function versionTuple(name: string): Array<[number, number | string]> {
  return String(name || "")
    .replace(/^v/i, "")
    .replace(/-/g, ".")
    .split(".")
    .map((piece) => (/^\d+$/.test(piece) ? [0, Number(piece)] : [1, piece]))
}

function versionAtLeast(name: string, min: string): boolean {
  if (!name || !min) return false
  const a = versionTuple(name)
  const b = versionTuple(min)
  const n = Math.max(a.length, b.length)
  for (let i = 0; i < n; i++) {
    const av = a[i] ?? [0, 0]
    const bv = b[i] ?? [0, 0]
    if (av[0] !== bv[0]) return av[0] > bv[0]
    if (av[1] < bv[1]) return false
    if (av[1] > bv[1]) return true
  }
  return true
}

export function caveatApplies(
  caveat: Caveat,
  version: string,
  bench?: string,
  collector?: string
): boolean {
  const benches = caveat.benchmarks ?? []
  if (bench && benches.length && !benches.includes(bench)) return false
  const collectors = caveat.collectors ?? []
  if (collector && collectors.length && !collectors.includes(collector)) return false
  const ids = caveat.applies_to_versions ?? []
  if (ids.length) return ids.includes(version)
  if (caveat.since_version && !versionAtLeast(version, caveat.since_version)) return false
  if (caveat.until_version && versionAtLeast(version, caveat.until_version)) return false
  return Boolean(version) || (!caveat.since_version && !ids.length)
}

export function caveatsFor(
  caveats: Caveat[],
  version: string,
  bench?: string,
  collector?: string
): Caveat[] {
  return caveats.filter((c) => caveatApplies(c, version, bench, collector))
}

export function sectionPeak(
  platforms: PlatformData[],
  benchName: string,
  unit: string,
  compareBundle: VersionSummary | null
): number {
  let peak = 0
  const otherById = new Map((compareBundle?.platforms ?? []).map((p) => [p.id, p]))
  const consider = (side: Record<string, BenchSideResult> | undefined) => {
    const entry = side?.[benchName]
    if (!entry) return
    if ((entry.unit || unit) !== unit) return
    const v = medianOf(side, benchName)
    if (v != null && v > peak) peak = v
  }
  for (const p of platforms) {
    consider(p.tgc)
    consider(p.conservative)
    const other = otherById.get(p.id)
    if (other) consider(other.tgc)
  }
  return peak || 1
}
