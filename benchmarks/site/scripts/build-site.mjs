#!/usr/bin/env node
/**
 * Assemble and statically pre-render the SolidJS + solid-ui tgc benchmark site.
 *
 * Output layout:
 *   /                   versions index (index.html)
 *   /compare/           dedicated multi-GC / multi-version / multi-compiler comparator
 *   /<version>/         version-specific benchmark snapshot (index.html + results.json)
 *   /assets/            shared CSS + JS bundle used by every page
 *   /versions.json      metadata + per-version summaries
 *   /sitemap.xml        crawlable sitemap
 *   /robots.txt         robots policy pointing to sitemap
 */

import fs from "node:fs"
import path from "node:path"
import { fileURLToPath, pathToFileURL } from "node:url"

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url))
const SITE_APP_DIR = path.resolve(SCRIPT_DIR, "..")
const DEFAULT_REPO = "https://github.com/dlang-supplemental/tgc"
const DEFAULT_SITE_URL = "https://dlang-supplemental.github.io/tgc"
const SCHEMA_VERSION = 1

const BENCH_ORDER = [
  "responsiveness_stall",
  "single_thread_throughput",
  "parallel_alloc"
]

const BENCH_FALLBACK_TITLES = {
  responsiveness_stall: "Worst main-thread stall while a worker thread allocates and collects",
  single_thread_throughput: "Single-threaded allocation and collection throughput",
  parallel_alloc: "Multi-threaded parallel allocation throughput"
}

const NOTES =
  "Timing benchmarks run on native GitHub-hosted runners (Windows, macOS, " +
  "Linux) and a FreeBSD 14 VM. Linux armhf and riscv64 are exercised in the " +
  "test workflow under QEMU, but they are excluded from this report because " +
  "emulation would distort timings. The linux-x86 LDC job runs in a " +
  "debian:testing i386 container (linux/386); treat those numbers as " +
  "indicative if the host emulates that platform."

const OS_ORDER = { windows: 0, macos: 1, linux: 2, freebsd: 3 }
const ARCH_ORDER = { x64: 0, x86: 1, arm64: 2, arm: 3 }
const COMP_ORDER = { ldc: 0, dmd: 1 }
const GC_ORDER = { tgc: 0, conservative: 1, precise: 2 }

function parseArgs(argv) {
  const args = {
    input: "",
    fromResults: "",
    history: path.resolve(SITE_APP_DIR, "../history"),
    meta: "",
    current: "",
    out: "",
    commit: "",
    runUrl: "",
    siteUrl: DEFAULT_SITE_URL
  }
  for (let i = 0; i < argv.length; i++) {
    const k = argv[i]
    const next = () => {
      if (i + 1 >= argv.length) throw new Error(`Missing value for ${k}`)
      return argv[++i]
    }
    if (k === "--input") args.input = path.resolve(next())
    else if (k === "--from-results") args.fromResults = path.resolve(next())
    else if (k === "--history") args.history = path.resolve(next())
    else if (k === "--meta") args.meta = path.resolve(next())
    else if (k === "--current") args.current = next()
    else if (k === "--out" || k === "--output" || k === "--site") args.out = path.resolve(next())
    else if (k === "--commit") args.commit = next()
    else if (k === "--run-url") args.runUrl = next()
    else if (k === "--site-url") args.siteUrl = next().replace(/\/+$/, "")
    else throw new Error(`Unknown option: ${k}`)
  }
  if (!args.out) throw new Error("--out <dir> is required")
  if (!args.current) throw new Error("--current <version> is required")
  if (!args.current.startsWith("v")) args.current = `v${args.current.replace(/^v/i, "")}`
  if (!args.meta) args.meta = path.join(args.history, "versions.json")
  return args
}

function readJson(filePath) {
  try {
    const raw = fs.readFileSync(filePath, "utf8")
    const parsed = JSON.parse(raw)
    return parsed && typeof parsed === "object" ? parsed : null
  } catch {
    return null
  }
}

function writeUtf8(filePath, content) {
  fs.mkdirSync(path.dirname(filePath), { recursive: true })
  fs.writeFileSync(filePath, content, "utf8")
}

function walkJsonFiles(root) {
  const out = []
  if (!root || !fs.existsSync(root)) return out
  const visit = (dir) => {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name))) {
      const full = path.join(dir, entry.name)
      if (entry.isDirectory()) visit(full)
      else if (entry.isFile() && entry.name.endsWith(".json")) out.push(full)
    }
  }
  visit(root)
  return out
}

function isJobResult(data) {
  return data && data.schema_version === SCHEMA_VERSION && Array.isArray(data.benchmarks) && "gc" in data
}

function isBundle(data) {
  return data && data.schema_version === SCHEMA_VERSION && Array.isArray(data.results)
}

function promoteParallelAllocThroughput(row) {
  for (const bench of row.benchmarks ?? []) {
    if (!bench || typeof bench !== "object" || bench.name !== "parallel_alloc") continue
    if (bench.unit === "allocs_per_sec" && bench.higher_is_better) continue
    const rate = bench.allocs_per_sec_summary
    if (bench.unit === "ms" && rate && typeof rate === "object") {
      const wall = bench.summary
      bench.unit = "allocs_per_sec"
      bench.higher_is_better = true
      bench.secondary_unit = "ms"
      bench.summary = rate
      if (wall && typeof wall === "object") bench.wall_ms_summary = wall
    }
  }
  return row
}

function formatTgcVersion(version) {
  const v = String(version ?? "").trim()
  if (!v) return ""
  if (/^v\d/i.test(v)) return `v${v.slice(1)}`
  if (/^\d/.test(v)) return `v${v}`
  return v
}

function tgcLabel(version) {
  const v = formatTgcVersion(version)
  return v ? `tgc ${v}` : "tgc"
}

function normalizeCompilerVersion(raw, compiler) {
  const text = String(raw ?? "").trim()
  if (!text) return ""

  const compactLdc = text.match(/^LDC\s+(\d+(?:\.\d+){1,3})(?:\s+\(D\s+([^)]+)\))?$/i)
  if (compactLdc && !text.includes("the LLVM")) {
    return compactLdc[2] ? `LDC ${compactLdc[1]} (D ${compactLdc[2]})` : `LDC ${compactLdc[1]}`
  }
  const compactDmd = text.match(/^DMD\s+(\d+(?:\.\d+){1,3})$/i)
  if (compactDmd) return `DMD ${compactDmd[1]}`

  const ldc = text.match(/LDC\s*-\s*the LLVM D compiler\s*\(([^)]+)\)/i)
  const based = text.match(/based on DMD\s+v?(\d+(?:\.\d+){1,3})/i)
  const dmd = text.match(/DMD(?:32|64)?(?:\s+D)?\s*Compiler\s+v?(\d+(?:\.\d+){1,3})/i)
  if (ldc) {
    const ver = ldc[1].trim().replace(/:$/, "")
    return based ? `LDC ${ver} (D ${based[1]})` : `LDC ${ver}`
  }
  if (dmd) return `DMD ${dmd[1]}`

  const frontend = text.match(/frontend\s+v?(\d+(?:\.\d+)?)/i)
  if (frontend) return `D ${frontend[1]}`

  const bare = text.match(/^v?(\d+(?:\.\d+){1,3})$/)
  if (bare) {
    const brand = { ldc: "LDC", dmd: "DMD", gdc: "GDC" }[String(compiler ?? "").toLowerCase()]
    return brand ? `${brand} ${bare[1]}` : bare[1]
  }
  return text.replace(/\r/g, "\n").split(/\s+/).filter(Boolean).join(" ").replace(/:$/, "")
}

function gcVersionFor(gcName, row, runVersion) {
  if (gcName === "tgc") return formatTgcVersion(row?.gc_version || runVersion) || "unknown"
  if (row?.gc_version) return String(row.gc_version)
  return normalizeCompilerVersion(row?.compiler_version, row?.compiler) || "unknown version"
}

function conservativeVersionFor(row) {
  if (!row) return ""
  return normalizeCompilerVersion(row.compiler_version, row.compiler)
}

function conservativeLabel(row) {
  const ver = conservativeVersionFor(row)
  return ver ? `conservative (${ver})` : "conservative (unknown version)"
}

function sortCompilerVersions(list) {
  const rank = (v) => (v.startsWith("DMD") ? 0 : v.startsWith("LDC") ? 1 : v.startsWith("GDC") ? 2 : 3)
  return [...list].sort((a, b) => rank(a) - rank(b) || a.localeCompare(b))
}

function uniqueConservativeVersions(pairs) {
  const seen = []
  for (const g of pairs) {
    const row = g.conservative ?? g.tgc ?? g.meta ?? {}
    const ver = conservativeVersionFor(row) || "unknown version"
    if (!seen.includes(ver)) seen.push(ver)
  }
  return sortCompilerVersions(seen)
}

function conservativeLegend(versions) {
  return versions.length ? `conservative (${versions.join(", ")})` : "conservative (unknown version)"
}

function buildGcGroups(pairs, runVersion) {
  const byGc = new Map()
  for (const g of pairs) {
    for (const [gcName, row] of Object.entries(g.byGc)) {
      if (!byGc.has(gcName)) byGc.set(gcName, new Set())
      byGc.get(gcName).add(gcVersionFor(gcName, row, runVersion))
    }
  }
  return Array.from(byGc.entries())
    .sort(([a], [b]) => (GC_ORDER[a] ?? 9) - (GC_ORDER[b] ?? 9) || a.localeCompare(b))
    .map(([name, vers]) => ({
      name,
      versions: sortCompilerVersions(Array.from(vers))
    }))
}

function platformKey(row) {
  return [
    String(row.os ?? ""),
    String(row.arch ?? ""),
    String(row.compiler ?? ""),
    row.emulated ? "1" : "0"
  ]
}

function platformLabel(row) {
  const base = `${row.os ?? "?"} ${row.arch ?? "?"} ${row.compiler ?? "?"}`
  return row.emulated ? `${base} (container/emulated)` : base
}

function sortPlatforms(list) {
  return [...list].sort((a, b) => {
    const ao = a.os ?? ""
    const aa = a.arch ?? ""
    const ac = a.compiler ?? ""
    const ae = a.emulated ? "1" : "0"
    const bo = b.os ?? ""
    const ba = b.arch ?? ""
    const bc = b.compiler ?? ""
    const be = b.emulated ? "1" : "0"
    return (
      (OS_ORDER[ao] ?? 9) - (OS_ORDER[bo] ?? 9) ||
      (ARCH_ORDER[aa] ?? 9) - (ARCH_ORDER[ba] ?? 9) ||
      (COMP_ORDER[ac] ?? 9) - (COMP_ORDER[bc] ?? 9) ||
      ae.localeCompare(be) ||
      ao.localeCompare(bo) ||
      aa.localeCompare(ba) ||
      ac.localeCompare(bc)
    )
  })
}

function groupPairs(results) {
  const groups = new Map()
  for (const row of results) {
    const key = platformKey(row)
    const id = key.join("|")
    let slot = groups.get(id)
    if (!slot) {
      slot = {
        key,
        id,
        label: platformLabel(row),
        os: String(row.os ?? ""),
        arch: String(row.arch ?? ""),
        compiler: String(row.compiler ?? ""),
        emulated: Boolean(row.emulated),
        tgc: null,
        conservative: null,
        byGc: {},
        meta: row
      }
      groups.set(id, slot)
    }
    const gcName = String(row.gc || "unknown")
    slot.byGc[gcName] = row
    if (gcName === "tgc") slot.tgc = row
    else if (gcName === "conservative") slot.conservative = row
  }
  return sortPlatforms(Array.from(groups.values()))
}

function benchList(pairs) {
  const meta = new Map()
  for (const g of pairs) {
    for (const row of Object.values(g.byGc)) {
      if (!row) continue
      for (const b of row.benchmarks ?? []) {
        if (b?.name && !meta.has(b.name)) meta.set(b.name, b)
      }
    }
  }
  const ordered = [
    ...BENCH_ORDER.filter((n) => meta.has(n)),
    ...Array.from(meta.keys()).filter((n) => !BENCH_ORDER.includes(n))
  ]
  return ordered.map((name) => {
    const info = meta.get(name)
    return {
      name,
      title: info.title || BENCH_FALLBACK_TITLES[name] || name,
      unit: info.unit || "",
      higher_is_better: Boolean(info.higher_is_better)
    }
  })
}

function sideSummary(row, includePasses) {
  const out = {}
  if (!row) return out
  for (const b of row.benchmarks ?? []) {
    if (!b?.name) continue
    out[b.name] = {
      unit: b.unit || "",
      higher_is_better: Boolean(b.higher_is_better),
      summary: b.summary || {},
      ...(includePasses ? { passes: Array.isArray(b.passes) ? b.passes : [] } : {})
    }
  }
  return out
}

function defaultMeta(version) {
  if (!version) return { id: "" }
  const tag = version.startsWith("v") ? version : `v${version}`
  return {
    id: tag,
    release_tag: tag,
    release_url: `${DEFAULT_REPO}/releases/tag/${tag}`,
    changelog_url: `${DEFAULT_REPO}/blob/main/CHANGELOG.adoc#changelog-${tag}`,
    summary: ""
  }
}

function metaFor(version, catalog) {
  const base = defaultMeta(version)
  const entry = catalog.get(version)
  if (!entry) return base
  const merged = { ...base }
  for (const [k, v] of Object.entries(entry)) {
    if (v || k === "summary") merged[k] = v
  }
  return merged
}

function compareVersionsDesc(a, b) {
  const parse = (s) =>
    String(s)
      .replace(/^v/i, "")
      .replace(/-/g, ".")
      .split(".")
      .map((p) => (/^\d+$/.test(p) ? [0, Number(p)] : [1, p]))
  const pa = parse(a)
  const pb = parse(b)
  const n = Math.max(pa.length, pb.length)
  for (let i = 0; i < n; i++) {
    const av = pa[i] ?? [0, 0]
    const bv = pb[i] ?? [0, 0]
    if (av[0] !== bv[0]) return bv[0] - av[0]
    if (av[1] !== bv[1]) {
      return typeof av[1] === "number" && typeof bv[1] === "number"
        ? bv[1] - av[1]
        : String(bv[1]).localeCompare(String(av[1]))
    }
  }
  return 0
}

function buildReportPlatforms(pairs, version, includePasses, fallbackCommit) {
  const tgcVer = formatTgcVersion(version)
  return pairs.map((g) => {
    const consRow = g.conservative ?? g.tgc ?? {}
    const anyRow = g.tgc ?? g.conservative ?? Object.values(g.byGc)[0] ?? {}
    const gcs = {}
    for (const [gcName, row] of Object.entries(g.byGc)) {
      const ver = gcVersionFor(gcName, row, version)
      gcs[gcName] = {
        version: ver,
        label: gcName === "tgc" ? tgcLabel(ver) : `${gcName} (${ver})`,
        benches: sideSummary(row, includePasses)
      }
    }
    return {
      id: g.id,
      label: g.label,
      os: g.os,
      arch: g.arch,
      compiler: g.compiler,
      emulated: g.emulated,
      tgc_version: tgcVer,
      tgc_label: tgcLabel(version),
      conservative_version: conservativeVersionFor(consRow) || "unknown version",
      conservative_label: conservativeLabel(consRow),
      compiler_version:
        normalizeCompilerVersion(anyRow.compiler_version, anyRow.compiler) ||
        String(anyRow.compiler_version ?? "") ||
        "unknown version",
      commit: String(anyRow.commit || fallbackCommit || ""),
      generated_at: String(anyRow.generated_at ?? ""),
      job: String(anyRow.job ?? ""),
      tgc: sideSummary(g.tgc, includePasses),
      conservative: sideSummary(g.conservative, includePasses),
      gcs
    }
  })
}

function summarizeBundle(bundle, catalog) {
  const version = String(bundle.version || "")
  const pairs = groupPairs(bundle.results || [])
  const meta = metaFor(version, catalog)
  const consVers = uniqueConservativeVersions(pairs)
  return {
    id: version || meta.id || "",
    release_tag: meta.release_tag || version,
    release_url: meta.release_url || "",
    changelog_url: meta.changelog_url || "",
    summary: meta.summary || "",
    commit: bundle.commit || "",
    generated_at: bundle.generated_at || "",
    run_url: bundle.run_url || "",
    tgc_version: formatTgcVersion(version) || version,
    tgc_label: tgcLabel(version),
    conservative_versions: consVers,
    conservative_label: conservativeLegend(consVers),
    gcs: buildGcGroups(pairs, version),
    benches: benchList(pairs),
    platforms: buildReportPlatforms(pairs, version, false, bundle.commit || "").map((p) => ({
      id: p.id,
      label: p.label,
      os: p.os,
      arch: p.arch,
      compiler: p.compiler,
      emulated: p.emulated,
      tgc_version: p.tgc_version,
      tgc_label: p.tgc_label,
      conservative_version: p.conservative_version,
      conservative_label: p.conservative_label,
      tgc: p.tgc,
      conservative: p.conservative,
      gcs: p.gcs
    }))
  }
}

function buildComparePageData(versionIds, bundlesByVersion, current, caveats) {
  const platformMap = new Map()
  const benchMetaMap = new Map()
  const series = []

  for (const runVer of versionIds) {
    const bundle = bundlesByVersion.get(runVer)
    const pairs = groupPairs(bundle.results || [])

    for (const b of benchList(pairs)) {
      if (!benchMetaMap.has(b.name)) benchMetaMap.set(b.name, b)
    }

    const byGcName = new Map()
    for (const g of pairs) {
      if (!platformMap.has(g.id)) {
        platformMap.set(g.id, {
          id: g.id,
          label: g.label,
          os: g.os,
          arch: g.arch,
          compiler: g.compiler,
          emulated: g.emulated
        })
      }
      for (const [gcName, row] of Object.entries(g.byGc)) {
        if (!byGcName.has(gcName)) byGcName.set(gcName, { versions: new Set(), byPlatform: {} })
        const gcVer = gcVersionFor(gcName, row, runVer)
        byGcName.get(gcName).versions.add(gcVer)
        byGcName.get(gcName).byPlatform[g.id] = {
          gcVersion: gcVer,
          benches: sideSummary(row, false)
        }
      }
    }

    const gcNames = Array.from(byGcName.keys()).sort(
      (a, b) => (GC_ORDER[a] ?? 9) - (GC_ORDER[b] ?? 9) || a.localeCompare(b)
    )
    for (const gcName of gcNames) {
      const entry = byGcName.get(gcName)
      const gcVersions = sortCompilerVersions(Array.from(entry.versions))
      const isTgc = gcName === "tgc"
      const versionLabel = isTgc ? formatTgcVersion(runVer) : `${runVer} run`
      series.push({
        id: `${gcName}@${runVer}`,
        gc: gcName,
        runVersion: runVer,
        gcLabel: gcName,
        versionLabel,
        label: isTgc ? `tgc ${formatTgcVersion(runVer)}` : `${gcName} (${runVer} run)`,
        gcVersions,
        byPlatform: entry.byPlatform
      })
    }
  }

  // Order series cleanly: group by GC order, then newest runVersion first
  series.sort(
    (a, b) =>
      (GC_ORDER[a.gc] ?? 9) - (GC_ORDER[b.gc] ?? 9) ||
      a.gc.localeCompare(b.gc) ||
      compareVersionsDesc(a.runVersion, b.runVersion)
  )

  const orderedBenches = [
    ...BENCH_ORDER.filter((n) => benchMetaMap.has(n)).map((n) => benchMetaMap.get(n)),
    ...Array.from(benchMetaMap.keys())
      .filter((n) => !BENCH_ORDER.includes(n))
      .map((n) => benchMetaMap.get(n))
  ]

  // Sensible default selection: latest tgc, previous tgc (if any), and latest conservative (or other GC)
  const defaultSelected = []
  const tgcSeries = series.filter((s) => s.gc === "tgc")
  const consSeries = series.filter((s) => s.gc === "conservative")
  const otherSeries = series.filter((s) => s.gc !== "tgc" && s.gc !== "conservative")

  if (tgcSeries[0]) defaultSelected.push(tgcSeries[0].id)
  if (tgcSeries[1]) defaultSelected.push(tgcSeries[1].id)
  if (consSeries[0]) defaultSelected.push(consSeries[0].id)
  for (const s of otherSeries) {
    if (s.runVersion === current && !defaultSelected.includes(s.id)) defaultSelected.push(s.id)
  }
  if (!defaultSelected.length && series[0]) defaultSelected.push(series[0].id)

  const defaultBaseline =
    consSeries[0]?.id ?? defaultSelected[defaultSelected.length - 1] ?? series[0]?.id ?? ""

  return {
    kind: "compare",
    versionsHref: "../",
    repoUrl: DEFAULT_REPO,
    current,
    notes: NOTES,
    benches: orderedBenches,
    platforms: sortPlatforms(Array.from(platformMap.values())),
    series,
    defaultSelected,
    defaultBaseline,
    caveats
  }
}

function headlinePlatformIds(pairs) {
  const wanted = [
    ["macos", "arm64", "ldc"],
    ["linux", "x64", "ldc"],
    ["windows", "x64", "ldc"],
    ["freebsd", "x64", "ldc"]
  ]
  const out = []
  for (const [os_, arch, comp] of wanted) {
    const match = pairs.find((g) => g.os === os_ && g.arch === arch && g.compiler === comp && !g.emulated)
    if (match) out.push(match.id)
  }
  return out
}

function safeJsonForScript(payload) {
  return JSON.stringify(payload)
    .replace(/</g, "\\u003c")
    .replace(/>/g, "\\u003e")
    .replace(/&/g, "\\u0026")
}

function escapeHtml(s) {
  return String(s ?? "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
}

function loadRawBundle(filePath) {
  const raw = readJson(filePath)
  if (!isBundle(raw)) throw new Error(`${filePath} is not a merged tgc results.json bundle`)
  return {
    ...raw,
    results: raw.results
      .filter((r) => isJobResult(r))
      .map((r) => promoteParallelAllocThroughput(structuredClone(r)))
  }
}

function loadCurrentBundle(args) {
  if (args.input) {
    const rows = []
    for (const file of walkJsonFiles(args.input)) {
      const base = path.basename(file)
      if (base === "versions.json" || base === "versions-data.json") continue
      const data = readJson(file)
      if (!data) continue
      if (isBundle(data) && base === "results.json") continue
      if (!isJobResult(data)) continue
      rows.push(promoteParallelAllocThroughput(structuredClone(data)))
    }
    if (!rows.length) throw new Error(`No benchmark JSON files found under ${args.input}`)
    const commit = args.commit || rows.find((r) => r.commit)?.commit || ""
    const generated = new Date().toISOString().replace(/\.\d{3}Z$/, "Z")
    return {
      schema_version: SCHEMA_VERSION,
      generated_at: generated,
      commit,
      run_url: args.runUrl || "",
      version: args.current,
      notes: [NOTES],
      results: rows
    }
  }
  const sourcePath = args.fromResults || path.join(args.out, args.current, "results.json")
  if (!fs.existsSync(sourcePath)) {
    const fallback = path.join(args.out, "results.json")
    if (fs.existsSync(fallback)) {
      const bundle = loadRawBundle(fallback)
      if (!bundle.version) bundle.version = args.current
      return bundle
    }
    throw new Error(`No --input or results.json found (${sourcePath})`)
  }
  const bundle = loadRawBundle(sourcePath)
  if (!bundle.version) bundle.version = args.current
  return bundle
}

async function main() {
  const args = parseArgs(process.argv.slice(2))

  const distDir = path.join(SITE_APP_DIR, "dist")
  const templatePath = path.join(distDir, "index.html")
  const ssrEntryPath = path.join(SITE_APP_DIR, ".ssr", "entry-server.js")
  if (!fs.existsSync(templatePath) || !fs.existsSync(ssrEntryPath)) {
    throw new Error("Client/SSR build outputs missing. Run `pnpm build` in benchmarks/site first.")
  }

  const templateHtml = fs.readFileSync(templatePath, "utf8")
  const { renderPage } = await import(pathToFileURL(ssrEntryPath).href)

  // Load catalog & caveats
  const metaData = fs.existsSync(args.meta) ? readJson(args.meta) : null
  const catalog = new Map()
  for (const entry of metaData?.versions ?? []) {
    if (entry?.id) catalog.set(String(entry.id), entry)
  }
  const caveats = (metaData?.caveats ?? []).filter((c) => c?.id)

  // Prepare output dir & copy shared Vite assets (one shared CSS + JS for all pages)
  fs.mkdirSync(args.out, { recursive: true })
  const outAssets = path.join(args.out, "assets")
  if (fs.existsSync(outAssets)) fs.rmSync(outAssets, { recursive: true, force: true })
  fs.cpSync(path.join(distDir, "assets"), outAssets, { recursive: true })

  // Load current version bundle and write results.json copies
  const currentBundle = loadCurrentBundle(args)
  writeUtf8(path.join(args.out, "results.json"), JSON.stringify(currentBundle, null, 2) + "\n")
  writeUtf8(
    path.join(args.out, args.current, "results.json"),
    JSON.stringify(currentBundle, null, 2) + "\n"
  )

  // Collect all versions (history + current)
  const bundlesByVersion = new Map()
  if (fs.existsSync(args.history)) {
    for (const entry of fs.readdirSync(args.history, { withFileTypes: true })) {
      if (!entry.isDirectory() || !entry.name.startsWith("v") || entry.name === args.current) continue
      const histResults = path.join(args.history, entry.name, "results.json")
      if (!fs.existsSync(histResults)) continue
      const dstResults = path.join(args.out, entry.name, "results.json")
      fs.mkdirSync(path.dirname(dstResults), { recursive: true })
      fs.copyFileSync(histResults, dstResults)
      const bundle = loadRawBundle(histResults)
      if (!bundle.version) bundle.version = entry.name
      bundlesByVersion.set(entry.name, bundle)
    }
  }
  bundlesByVersion.set(args.current, currentBundle)

  const versionIds = Array.from(bundlesByVersion.keys()).sort(compareVersionsDesc)
  const summaries = versionIds.map((id) => summarizeBundle(bundlesByVersion.get(id), catalog))

  // Write /versions.json
  const versionsPayload = {
    schema_version: SCHEMA_VERSION,
    versions: summaries,
    caveats
  }
  writeUtf8(path.join(args.out, "versions.json"), JSON.stringify(versionsPayload, null, 2) + "\n")

  // Helper to assemble HTML from Vite template + SSR output
  const composeHtml = ({ title, description, assetPrefix, pageData, jsonLd }) => {
    const { html: appHtml, hydrationScript, themeScript } = renderPage(pageData)
    let doc = templateHtml
      .replace(/<title>[\s\S]*?<\/title>/, `<title>${escapeHtml(title)}</title>`)
      .replaceAll('href="./assets/', `href="${assetPrefix}assets/`)
      .replaceAll('src="./assets/', `src="${assetPrefix}assets/`)

    const headInject = [
      `<meta name="description" content="${escapeHtml(description)}">`,
      `<script>${themeScript}</script>`,
      hydrationScript,
      `<script type="application/ld+json">${safeJsonForScript(jsonLd)}</script>`
    ].join("\n  ")

    const dataScript = `<script type="application/json" id="tgc-page-data">${safeJsonForScript(pageData)}</script>`

    doc = doc
      .replace("<!--tgc-head-->", headInject)
      .replace("<!--tgc-app-->", appHtml)
      .replace("<!--tgc-data-->", dataScript)
    return doc
  }

  // Render each /<version>/index.html (version-specific release snapshot)
  for (const id of versionIds) {
    const bundle = bundlesByVersion.get(id)
    const pairs = groupPairs(bundle.results || [])
    const versionMeta = metaFor(id, catalog)
    const consVers = uniqueConservativeVersions(pairs)
    const reportData = {
      kind: "report",
      version: id,
      versionsHref: "../",
      compareHref: `../compare/?series=${encodeURIComponent(`tgc@${id},conservative@${id}`)}&baseline=${encodeURIComponent(`conservative@${id}`)}`,
      dataHref: "../versions.json",
      repoUrl: DEFAULT_REPO,
      generatedAt: String(bundle.generated_at || ""),
      commit: String(bundle.commit || ""),
      runUrl: String(bundle.run_url || ""),
      nResults: (bundle.results || []).length,
      notes: NOTES,
      meta: versionMeta,
      tgcVersion: formatTgcVersion(id) || id,
      tgcLabel: tgcLabel(id),
      conservativeVersions: consVers,
      conservativeLabel: conservativeLegend(consVers),
      benches: benchList(pairs),
      platforms: buildReportPlatforms(pairs, id, true, bundle.commit || ""),
      headlineIds: headlinePlatformIds(pairs),
      caveats
    }
    const pageHtml = composeHtml({
      title: `tgc benchmark report — ${id}`,
      description: `Version-specific tgc ${id} benchmark snapshot across Windows, macOS, Linux, and FreeBSD.`,
      assetPrefix: "../",
      pageData: reportData,
      jsonLd: {
        "@context": "https://schema.org",
        "@type": "Dataset",
        name: `tgc ${id} benchmark report`,
        description: versionMeta.summary || `Benchmark snapshot for tgc ${id}.`,
        url: `${args.siteUrl}/${id}/`,
        distribution: {
          "@type": "DataDownload",
          encodingFormat: "application/json",
          contentUrl: `${args.siteUrl}/${id}/results.json`
        }
      }
    })
    writeUtf8(path.join(args.out, id, "index.html"), pageHtml)
  }

  // Render dedicated /compare/index.html (multi-GC, multi-version, multi-compiler comparator)
  const compareData = buildComparePageData(versionIds, bundlesByVersion, args.current, caveats)
  const compareHtml = composeHtml({
    title: "Compare GCs & versions — tgc benchmarks",
    description:
      "Compare multiple D garbage collectors, versions, compilers, and operating systems side by side.",
    assetPrefix: "../",
    pageData: compareData,
    jsonLd: {
      "@context": "https://schema.org",
      "@type": "WebPage",
      name: "Compare GCs & versions — tgc benchmarks",
      url: `${args.siteUrl}/compare/`
    }
  })
  writeUtf8(path.join(args.out, "compare", "index.html"), compareHtml)

  // Render site root /index.html (versions index)
  const indexData = {
    kind: "index",
    current: args.current,
    repoUrl: DEFAULT_REPO,
    compareHref: "compare/",
    versions: summaries
  }
  const indexHtml = composeHtml({
    title: "tgc benchmark reports by version",
    description:
      "Versioned multi-platform benchmark reports comparing the tgc thread-local garbage collector against druntime's conservative GC and other collectors.",
    assetPrefix: "./",
    pageData: indexData,
    jsonLd: {
      "@context": "https://schema.org",
      "@type": "CollectionPage",
      name: "tgc benchmark reports by version",
      url: `${args.siteUrl}/`,
      hasPart: [
        {
          "@type": "WebPage",
          name: "Compare GCs & versions",
          url: `${args.siteUrl}/compare/`
        },
        ...versionIds.map((id) => ({
          "@type": "Dataset",
          name: `tgc ${id} benchmark report`,
          url: `${args.siteUrl}/${id}/`
        }))
      ]
    }
  })
  writeUtf8(path.join(args.out, "index.html"), indexHtml)

  // Clean up legacy versions.html if present
  const staleVersionsHtml = path.join(args.out, "versions.html")
  if (fs.existsSync(staleVersionsHtml)) fs.unlinkSync(staleVersionsHtml)

  // Write crawlability files: sitemap.xml + robots.txt
  const urls = [
    `${args.siteUrl}/`,
    `${args.siteUrl}/compare/`,
    ...versionIds.map((id) => `${args.siteUrl}/${id}/`)
  ]
  const sitemapXml =
    '<?xml version="1.0" encoding="UTF-8"?>\n' +
    '<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n' +
    urls.map((u) => `  <url><loc>${escapeHtml(u)}</loc></url>`).join("\n") +
    "\n</urlset>\n"
  writeUtf8(path.join(args.out, "sitemap.xml"), sitemapXml)
  writeUtf8(
    path.join(args.out, "robots.txt"),
    `User-agent: *\nAllow: /\nSitemap: ${args.siteUrl}/sitemap.xml\n`
  )

  console.log(
    `Built SolidJS + solid-ui benchmark site at ${args.out} (${versionIds.length} versions: ${versionIds.join(", ")}, plus /compare/)`
  )
}

main().catch((err) => {
  console.error(err)
  process.exit(1)
})
