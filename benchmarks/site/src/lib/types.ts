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
  benches: BenchMeta[]
  platforms: Array<{
    id: string
    label: string
    tgc_version: string
    tgc_label: string
    conservative_version: string
    conservative_label: string
    tgc: Record<string, BenchSideResult>
    conservative: Record<string, BenchSideResult>
  }>
}

export interface IndexPageData {
  kind: "index"
  current: string
  repoUrl: string
  versions: VersionSummary[]
}

export interface ReportPageData {
  kind: "report"
  version: string
  versionsHref: string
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
  compare: VersionSummary[]
  caveats: Caveat[]
}

export type PageData = IndexPageData | ReportPageData
