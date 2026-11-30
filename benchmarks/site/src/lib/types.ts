export interface BenchSummaryStats {
  median?: number | null
  min?: number | null
  max?: number | null
  p95?: number | null
}

export interface BenchSideResult {
  unit: string
  higher_is_better: boolean
  summary: BenchSummaryStats
  passes?: Array<Record<string, unknown>>
}

export interface BenchMeta {
  name: string
  title: string
  unit: string
  higher_is_better: boolean
}

export interface GcVersionGroup {
  name: string
  versions: string[]
}

export interface PlatformData {
  id: string
  label: string
  os: string
  arch: string
  compiler: string
  emulated: boolean
  tgc_version: string
  tgc_label: string
  conservative_version: string
  conservative_label: string
  compiler_version: string
  commit: string
  generated_at: string
  job: string
  tgc: Record<string, BenchSideResult>
  conservative: Record<string, BenchSideResult>
  /** Generalized map of gc name -> benchmark results (includes tgc, conservative, and any future GC). */
  gcs?: Record<
    string,
    {
      version: string
      label: string
      benches: Record<string, BenchSideResult>
    }
  >
}

export interface VersionMeta {
  id: string
  release_tag?: string
  release_url?: string
  changelog_url?: string
  summary?: string
}

export interface Caveat {
  id: string
  badge?: string
  title?: string
  summary?: string
  detail?: string
  benchmarks?: string[]
  collectors?: string[]
  applies_to_versions?: string[]
  since_version?: string
  until_version?: string
}

export interface VersionSummary {
  id: string
  release_tag: string
  release_url: string
  changelog_url: string
  summary: string
  commit: string
  generated_at: string
  run_url: string
  tgc_version: string
  tgc_label: string
  conservative_versions: string[]
  conservative_label: string
  gcs: GcVersionGroup[]
  benches: BenchMeta[]
  platforms: Array<{
    id: string
    label: string
    os?: string
    arch?: string
    compiler?: string
    emulated?: boolean
    tgc_version: string
    tgc_label: string
    conservative_version: string
    conservative_label: string
    tgc: Record<string, BenchSideResult>
    conservative: Record<string, BenchSideResult>
    gcs?: Record<
      string,
      {
        version: string
        label: string
        benches: Record<string, BenchSideResult>
      }
    >
  }>
}

export interface CompareSeries {
  /** Stable identifier e.g. "tgc@v0.2.0" or "conservative@v0.1.2" */
  id: string
  /** GC implementation name e.g. "tgc", "conservative", "precise" */
  gc: string
  /** Benchmark release/run id e.g. "v0.2.0" */
  runVersion: string
  /** Display name of the GC */
  gcLabel: string
  /** Compact version/sub-label (for tgc: "v0.2.0"; for druntime GCs: "v0.2.0 run") */
  versionLabel: string
  /** Short single-line label for headers & dropdowns */
  label: string
  /** Distinct versions seen for this GC in this run */
  gcVersions: string[]
  /** Platform id -> per-platform benchmark data and specific GC/compiler version */
  byPlatform: Record<
    string,
    {
      gcVersion: string
      benches: Record<string, BenchSideResult>
    }
  >
}

export interface ComparePlatform {
  id: string
  label: string
  os: string
  arch: string
  compiler: string
  emulated: boolean
}

export interface IndexPageData {
  kind: "index"
  current: string
  repoUrl: string
  compareHref: string
  versions: VersionSummary[]
}

export interface ReportPageData {
  kind: "report"
  version: string
  versionsHref: string
  compareHref: string
  dataHref: string
  repoUrl: string
  generatedAt: string
  commit: string
  runUrl: string
  nResults: number
  notes: string
  meta: VersionMeta
  tgcVersion: string
  tgcLabel: string
  conservativeVersions: string[]
  conservativeLabel: string
  benches: BenchMeta[]
  platforms: PlatformData[]
  headlineIds: string[]
  caveats: Caveat[]
}

export interface ComparePageData {
  kind: "compare"
  versionsHref: string
  repoUrl: string
  current: string
  notes: string
  benches: BenchMeta[]
  platforms: ComparePlatform[]
  series: CompareSeries[]
  defaultSelected: string[]
  defaultBaseline: string
  caveats: Caveat[]
}

export type PageData = IndexPageData | ReportPageData | ComparePageData
