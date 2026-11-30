import { ChevronRight } from "lucide-solid"
import { For, Show, createMemo, createSignal, onMount } from "solid-js"

import { ThemeToggle } from "~/components/ThemeToggle"
import { Badge } from "~/components/ui/badge"
import { Callout } from "~/components/ui/callout"
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from "~/components/ui/card"
import { Collapsible, CollapsibleContent, CollapsibleTrigger } from "~/components/ui/collapsible"
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue
} from "~/components/ui/select"
import { Switch, SwitchControl, SwitchLabel, SwitchThumb } from "~/components/ui/switch"
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from "~/components/ui/table"
import { Tabs, TabsList, TabsTrigger } from "~/components/ui/tabs"
import { Tooltip, TooltipContent, TooltipTrigger } from "~/components/ui/tooltip"
import {
  caveatsFor,
  deltaParts,
  fmtNum,
  formatTgcVersion,
  medianOf,
  ratioText,
  sectionPeak
} from "~/lib/format"
import type { BenchSideResult, Caveat, ReportPageData, VersionSummary } from "~/lib/types"
import { cn } from "~/lib/utils"

type ScaleMode = "item" | "section"

const PASS_PREFERRED_KEYS = [
  "stall_ms",
  "ticks",
  "worker_collections",
  "wall_ms",
  "allocs_per_sec",
  "allocs"
]

const PASS_UNIT_FOR: Record<string, string> = {
  stall_ms: "ms",
  wall_ms: "ms",
  allocs_per_sec: "allocs_per_sec"
}

function WhoLabel(props: { kind: "tgc" | "cons" | "cmp"; name: string; version?: string; class?: string }) {
  const colorCls = () =>
    props.kind === "tgc" ? "text-tgc" : props.kind === "cons" ? "text-cons" : "text-cmp"
  const inlineVersion = () => props.kind === "tgc" || props.kind === "cmp"
  return (
    <span class={cn("block min-w-0 text-[0.76rem] font-semibold leading-tight", colorCls(), props.class)}>
      <span>{props.name}</span>
      <Show when={props.version}>
        <span
          class={
            inlineVersion()
              ? "ml-1 inline whitespace-nowrap text-[0.72rem] font-medium opacity-90"
              : "block break-words text-[0.68rem] font-medium opacity-90"
          }
        >
          {props.version}
        </span>
      </Show>
    </span>
  )
}

function PassBreakdownTable(props: { bench: BenchSideResult | undefined }) {
  const passes = () => props.bench?.passes ?? []
  const keys = createMemo(() => {
    const rows = passes()
    if (!rows.length) return []
    const out: string[] = []
    const seen = new Set<string>()
    for (const k of PASS_PREFERRED_KEYS) {
      if (rows.some((p) => p && k in p)) {
        out.push(k)
        seen.add(k)
      }
    }
    for (const p of rows) {
      if (!p) continue
      for (const k of Object.keys(p)) {
        if (!seen.has(k)) {
          out.push(k)
          seen.add(k)
        }
      }
    }
    return out
  })

  return (
    <Show
      when={passes().length > 0}
      fallback={<p class="text-sm text-muted-foreground">No passes recorded.</p>}
    >
      <Table class="my-1.5">
        <TableHeader>
          <TableRow class="hover:bg-transparent">
            <TableHead class="text-left">Pass</TableHead>
            <For each={keys()}>{(k) => <TableHead>{k}</TableHead>}</For>
          </TableRow>
        </TableHeader>
        <TableBody>
          <For each={passes()}>
            {(row, idx) => (
              <TableRow>
                <TableCell class="text-left">{idx() + 1}</TableCell>
                <For each={keys()}>
                  {(k) => {
                    const val = row[k]
                    const unit = PASS_UNIT_FOR[k]
                    const display =
                      unit && typeof val === "number"
                        ? fmtNum(val, unit)
                        : val == null
                          ? "—"
                          : String(val)
                    return <TableCell>{display}</TableCell>
                  }}
                </For>
              </TableRow>
            )}
          </For>
        </TableBody>
      </Table>
    </Show>
  )
}

function BarRowLine(props: {
  name: string
  kind: "tgc" | "cons" | "cmp"
  version?: string
  value: number | null
  unit: string
  peak: number
  caveat?: boolean
  ratio?: string
}) {
  const widthPct = () => {
    if (props.value == null || !Number.isFinite(props.value)) return 0
    return props.peak > 0 ? Math.max(2, Math.min(100, (props.value / props.peak) * 100)) : 2
  }
  const barColorCls = () =>
    props.kind === "tgc" ? "bg-tgc-bar" : props.kind === "cons" ? "bg-cons-bar" : "bg-cmp-bar"

  return (
    <div class="bar-row-grid my-1">
      <WhoLabel kind={props.kind} name={props.name} version={props.version} class="bar-who" />
      <div class="bar-track min-h-[1.15rem] flex-1 overflow-hidden rounded bg-bar-track">
        <Show when={props.value != null && Number.isFinite(props.value)}>
          <span
            class={cn(
              "block min-h-[1.15rem]",
              barColorCls(),
              props.caveat && "bar-caveat-stripe"
            )}
            style={{ width: `${widthPct().toFixed(1)}%` }}
          />
        </Show>
      </div>
      <span
        class={cn(
          "bar-val min-w-[5rem] whitespace-nowrap text-right text-[0.8rem] tabular-nums",
          props.value == null ? "text-muted-foreground" : "text-foreground"
        )}
      >
        {props.value == null ? "no data" : fmtNum(props.value, props.unit)}
      </span>
      <div class="bar-ratio min-h-[1.15rem] whitespace-nowrap text-left text-[0.82rem] font-semibold leading-snug text-tgc">
        {props.ratio && props.ratio !== "—" ? props.ratio : ""}
      </div>
    </div>
  )
}

export function ReportPage(props: { data: ReportPageData }) {
  const [scale, setScale] = createSignal<ScaleMode>("item")
  const [compareList, setCompareList] = createSignal<VersionSummary[]>(props.data.compare ?? [])
  const [compareOn, setCompareOn] = createSignal(false)

  const availableCompare = createMemo(() =>
    compareList().filter((v) => v.id && v.id !== props.data.version && v.platforms?.length)
  )

  const [selectedCompareId, setSelectedCompareId] = createSignal<string>(
    availableCompare()[0]?.id ?? ""
  )

  onMount(() => {
    if (!props.data.dataHref) return
    fetch(props.data.dataHref, { credentials: "same-origin" })
      .then((res) => (res.ok ? res.json() : null))
      .then((extra: { versions?: VersionSummary[]; compare?: VersionSummary[] } | null) => {
        if (!extra) return
        const incoming = extra.versions ?? extra.compare ?? []
        if (!Array.isArray(incoming) || !incoming.length) return
        setCompareList((prev) => {
          const have = new Set(prev.map((v) => v.id))
          const next = [...prev]
          for (const v of incoming) {
            if (!v?.id || v.id === props.data.version || have.has(v.id)) continue
            if (v.platforms?.length) {
              next.push(v)
              have.add(v.id)
            }
          }
          return next
        })
        if (!selectedCompareId()) {
          const first = availableCompare()[0]?.id ?? ""
          if (first) setSelectedCompareId(first)
        }
      })
      .catch(() => {
        // Embedded compare data is already present for offline/file:// use.
      })
  })

  const compareIds = createMemo(() => availableCompare().map((v) => v.id))
  const compareDisabled = createMemo(() => compareIds().length === 0)

  const activeCompareBundle = createMemo<VersionSummary | null>(() => {
    if (!compareOn() || !selectedCompareId()) return null
    return availableCompare().find((v) => v.id === selectedCompareId()) ?? null
  })

  const otherPlatformMap = createMemo(() => {
    const bundle = activeCompareBundle()
    return new Map((bundle?.platforms ?? []).map((p) => [p.id, p]))
  })

  const headlinePlatforms = createMemo(() => {
    const byId = new Map(props.data.platforms.map((p) => [p.id, p]))
    return props.data.headlineIds
      .map((id) => byId.get(id))
      .filter((p): p is NonNullable<typeof p> => Boolean(p))
  })

  const shortCommit = () => (props.data.commit || "").slice(0, 7)

  const dedupedCaveatsForSection = (benchName: string): Caveat[] => {
    const list = [...caveatsFor(props.data.caveats, props.data.version, benchName, "tgc")]
    const cmpVer = activeCompareBundle()?.id
    if (cmpVer) {
      list.push(...caveatsFor(props.data.caveats, cmpVer, benchName, "tgc"))
    }
    const seen = new Set<string>()
    return list.filter((c) => {
      if (seen.has(c.id)) return false
      seen.add(c.id)
      return true
    })
  }

  return (
    <div class="flex min-h-svh flex-col">
      <header class="tgc-header py-8">
        <div class="mx-auto grid max-w-[1100px] grid-cols-[minmax(0,1fr)_auto] items-start gap-4 px-5">
          <div class="min-w-0">
            <h1 class="m-0 text-[1.9rem] font-bold tracking-tight">tgc benchmark report</h1>
            <p class="tgc-header-muted mt-1.5 text-[0.98rem]">
              Thread-local GC (<code>{props.data.tgcLabel}</code>) versus druntime&apos;s default
              stop-the-world collector (<code>{props.data.conservativeLabel}</code>).
            </p>
            <div class="tgc-header-muted mt-3 flex flex-wrap gap-x-5 gap-y-1.5 text-[0.9rem]">
              <span>
                Commit{" "}
                <Show when={props.data.commit} fallback="unknown">
                  <a href={`${props.data.repoUrl}/commit/${props.data.commit}`}>{shortCommit()}</a>
                </Show>
              </span>
              <span>
                <Show when={props.data.runUrl} fallback="local render">
                  <a href={props.data.runUrl}>workflow run</a>
                </Show>
              </span>
              <span>Generated {props.data.generatedAt}</span>
              <span>{props.data.nResults} result files</span>
              <span>
                <a href="results.json">results.json</a>
              </span>
              <Show when={props.data.version}>
                <span>
                  Release{" "}
                  <Show
                    when={props.data.meta.release_url}
                    fallback={<code>{props.data.version}</code>}
                  >
                    <a href={props.data.meta.release_url}>
                      <code>{props.data.version}</code>
                    </a>
                  </Show>
                </span>
              </Show>
              <Show when={props.data.meta.changelog_url}>
                <span>
                  <a href={props.data.meta.changelog_url}>Changelog</a>
                </span>
              </Show>
              <Show when={props.data.versionsHref}>
                <span>
                  <a href={props.data.versionsHref}>All versions</a>
                </span>
              </Show>
            </div>
          </div>
          <ThemeToggle />
        </div>
      </header>

      <div
        class="tgc-controls sticky top-0 z-30 border-b border-border py-2.5 backdrop-blur-md max-[800px]:static"
        role="region"
        aria-label="Chart scale and version comparison"
      >
        <div class="mx-auto flex max-w-[1100px] flex-wrap items-center gap-x-5 gap-y-3 px-5">
          <Tabs
            value={scale()}
            onChange={(val) => setScale(val === "section" ? "section" : "item")}
          >
            <TabsList aria-label="Bar chart scale">
              <TabsTrigger value="item" id="scale-item">
                Per-item scale
              </TabsTrigger>
              <TabsTrigger value="section" id="scale-section">
                Section-normalized scale
              </TabsTrigger>
            </TabsList>
          </Tabs>

          <div class="flex flex-wrap items-center gap-x-3 gap-y-2">
            <Show
              when={!compareDisabled()}
              fallback={
                <Tooltip>
                  <TooltipTrigger as="div" class="inline-flex items-center gap-3">
                    <Switch
                      checked={false}
                      disabled={true}
                      class="inline-flex items-center gap-2"
                    >
                      <SwitchControl id="compare-toggle">
                        <SwitchThumb />
                      </SwitchControl>
                      <SwitchLabel>Compare with</SwitchLabel>
                    </Switch>
                    <span class="inline-flex min-h-10 items-center rounded-md border border-input bg-muted px-3 text-sm font-semibold text-muted-foreground opacity-75">
                      No other versions
                    </span>
                  </TooltipTrigger>
                  <TooltipContent>No other saved versions are available to compare.</TooltipContent>
                </Tooltip>
              }
            >
              <Switch
                checked={compareOn()}
                onChange={(checked) => setCompareOn(checked)}
                class="inline-flex items-center gap-2"
              >
                <SwitchControl id="compare-toggle">
                  <SwitchThumb />
                </SwitchControl>
                <SwitchLabel>Compare with</SwitchLabel>
              </Switch>

              <Select
                options={compareIds()}
                value={selectedCompareId()}
                onChange={(val) => {
                  if (val) {
                    setSelectedCompareId(val)
                    if (!compareOn()) setCompareOn(true)
                  }
                }}
                placeholder="Choose version"
                itemComponent={(itemProps) => (
                  <SelectItem item={itemProps.item}>{itemProps.item.rawValue}</SelectItem>
                )}
              >
                <SelectTrigger id="compare-version" aria-label="Comparison version">
                  <SelectValue<string>>{(state) => state.selectedOption()}</SelectValue>
                </SelectTrigger>
                <SelectContent />
              </Select>
            </Show>

            <span class="text-[0.84rem] text-muted-foreground">
              When on, the other version&apos;s tgc bars are added. Multipliers on every tgc row are
              versus this report&apos;s conservative baseline.
            </span>
          </div>
        </div>
      </div>

      <main class="mx-auto w-full max-w-[1100px] flex-1 px-5 py-5">
        <Show
          when={
            props.data.version ||
            props.data.meta.summary ||
            props.data.meta.changelog_url ||
            props.data.meta.release_url
          }
        >
          <Callout variant="accent" aria-label="What changed in this version" class="mb-4">
            <p class="mb-1.5 font-semibold">
              <Show
                when={props.data.meta.release_url}
                fallback={<span>Release <code>{props.data.version}</code></span>}
              >
                <a href={props.data.meta.release_url} class="tgc-link">
                  Release {props.data.version}
                </a>
              </Show>
              <Show when={props.data.meta.changelog_url}>
                {" · "}
                <a href={props.data.meta.changelog_url} class="tgc-link">
                  Changelog entry
                </a>
              </Show>
            </p>
            <Show when={props.data.meta.summary}>
              <p class="m-0 text-foreground">{props.data.meta.summary}</p>
            </Show>
          </Callout>
        </Show>

        <Callout variant="info" class="mb-4">
          {props.data.notes}
        </Callout>

        <div class="mb-5 flex flex-wrap gap-x-5 gap-y-1.5 text-[0.9rem]" aria-label="Series colors">
          <span class="inline-flex items-center gap-1.5">
            <span class="inline-block size-3.5 rounded-[2px] bg-tgc-bar" />
            {props.data.tgcLabel}
          </span>
          <span class="inline-flex items-center gap-1.5">
            <span class="inline-block size-3.5 rounded-[2px] bg-cons-bar" />
            {props.data.conservativeLabel}
          </span>
          <Show when={activeCompareBundle()}>
            {(cmp) => (
              <span class="inline-flex items-center gap-1.5">
                <span class="inline-block size-3.5 rounded-[2px] bg-cmp-bar" />
                tgc {cmp().id}
              </span>
            )}
          </Show>
        </div>

        <h2 class="mt-6 text-[1.35rem] font-bold tracking-tight">
          Headline: worst main-thread stall
        </h2>
        <p class="mt-1 text-[0.94rem] text-muted-foreground">
          While a worker thread allocates and calls <code>GC.collect()</code>, the main thread ticks
          with a 1&nbsp;ms sleep and records the worst tick. Lower is better. This is tgc&apos;s
          core advantage over a process-wide stop-the-world collector.
        </p>

        <div class="my-4 grid grid-cols-[repeat(auto-fit,minmax(min(100%,245px),1fr))] gap-3.5">
          <Show
            when={headlinePlatforms().length > 0}
            fallback={
              <p class="text-sm text-muted-foreground">
                No headline platforms were present in this run.
              </p>
            }
          >
            <For each={headlinePlatforms()}>
              {(p) => {
                const tgcVal = () => medianOf(p.tgc, "responsiveness_stall")
                const consVal = () => medianOf(p.conservative, "responsiveness_stall")
                const stallRatio = () =>
                  ratioText(tgcVal(), consVal(), false, "responsiveness_stall")
                const cmpOther = () => otherPlatformMap().get(p.id)
                const cmpVal = () =>
                  cmpOther() ? medianOf(cmpOther()!.tgc, "responsiveness_stall") : null
                const cmpRatio = () =>
                  ratioText(cmpVal(), consVal(), false, "responsiveness_stall")

                return (
                  <Card data-card-platform={p.id}>
                    <CardHeader>
                      <CardTitle>{p.label}</CardTitle>
                      <CardDescription>Median worst main-thread stall</CardDescription>
                    </CardHeader>
                    <CardContent class="flex flex-col gap-2.5">
                      <div class="grid min-w-0 grid-cols-[minmax(0,1fr)_auto] items-baseline gap-x-2.5 gap-y-0.5">
                        <WhoLabel kind="tgc" name="tgc" version={props.data.tgcVersion} />
                        <span class="whitespace-nowrap text-right text-[1.2rem] font-bold tabular-nums text-tgc">
                          {fmtNum(tgcVal(), "ms")}
                        </span>
                        <Show when={stallRatio() !== "—"}>
                          <span class="col-span-2 text-[0.85rem] font-semibold text-tgc">
                            {stallRatio()}
                          </span>
                        </Show>
                      </div>

                      <div class="grid min-w-0 grid-cols-[minmax(0,1fr)_auto] items-baseline gap-x-2.5 gap-y-0.5">
                        <WhoLabel
                          kind="cons"
                          name="conservative"
                          version={p.conservative_version}
                        />
                        <span class="whitespace-nowrap text-right text-[1.2rem] font-bold tabular-nums text-cons">
                          {fmtNum(consVal(), "ms")}
                        </span>
                      </div>

                      <Show when={activeCompareBundle()}>
                        {(cmp) => (
                          <div class="mt-0.5 grid min-w-0 grid-cols-[minmax(0,1fr)_auto] items-baseline gap-x-2.5 gap-y-0.5 border-t border-dashed border-border pt-2.5">
                            <WhoLabel
                              kind="cmp"
                              name="tgc"
                              version={formatTgcVersion(cmp().id)}
                            />
                            <span class="whitespace-nowrap text-right text-[1.2rem] font-bold tabular-nums text-cmp">
                              {fmtNum(cmpVal(), "ms")}
                            </span>
                            <Show when={cmpRatio() !== "—"}>
                              <span class="col-span-2 text-[0.85rem] font-semibold text-tgc">
                                {cmpRatio()}
                              </span>
                            </Show>
                          </div>
                        )}
                      </Show>
                    </CardContent>
                  </Card>
                )
              }}
            </For>
          </Show>
        </div>

        <For each={props.data.benches}>
          {(bench) => {
            const currentCaveats = createMemo(() =>
              caveatsFor(props.data.caveats, props.data.version, bench.name, "tgc")
            )
            const sectionCaveats = createMemo(() => dedupedCaveatsForSection(bench.name))
            const sectionPeakVal = createMemo(() =>
              sectionPeak(props.data.platforms, bench.name, bench.unit, activeCompareBundle())
            )
            const cmpCaveat = createMemo(() => {
              const cmpVer = activeCompareBundle()?.id
              return Boolean(
                cmpVer && caveatsFor(props.data.caveats, cmpVer, bench.name, "tgc").length
              )
            })

            return (
              <section
                id={bench.name}
                data-bench={bench.name}
                class={cn(
                  "mt-8",
                  sectionCaveats().length > 0 &&
                    "caveat-section -mx-2.5 rounded-xl px-2.5 pb-2 pt-1.5"
                )}
              >
                <h2 class="flex flex-wrap items-center gap-2 text-[1.35rem] font-bold tracking-tight">
                  <span>{bench.title}</span>
                  <For each={currentCaveats()}>
                    {(c) => (
                      <>
                        <Badge variant="caveat">{c.badge || "Caveat"}</Badge>
                        <Show when={c.title && c.title !== (c.badge || "Caveat")}>
                          <Badge variant="caveat">{c.title}</Badge>
                        </Show>
                      </>
                    )}
                  </For>
                </h2>

                <For each={currentCaveats()}>
                  {(c) => (
                    <Callout variant="caveat" aria-label="Measurement caveat" class="my-3">
                      <div class="mb-1.5 flex flex-wrap gap-1.5">
                        <Badge variant="caveat">{c.badge || "Caveat"}</Badge>
                        <Show when={c.title && c.title !== (c.badge || "Caveat")}>
                          <Badge variant="caveat">{c.title}</Badge>
                        </Show>
                      </div>
                      <Show when={c.summary || c.title}>
                        <p class="font-semibold">{c.summary || c.title}</p>
                      </Show>
                      <Show when={c.detail}>
                        <p class="mt-1.5">{c.detail}</p>
                      </Show>
                    </Callout>
                  )}
                </For>

                <p class="mt-1 text-[0.92rem] text-muted-foreground">
                  Primary unit: {bench.unit || "value"}.{" "}
                  {bench.higher_is_better ? "higher is better" : "lower is better"}. Numbers stay in
                  their natural units; use the scale tabs to change only the bar widths.
                </p>

                <Table>
                  <TableHeader>
                    <TableRow class="hover:bg-transparent">
                      <TableHead rowspan={2} class="whitespace-nowrap text-left">
                        Platform
                      </TableHead>
                      <TableHead colspan={4} class="text-center">
                        {props.data.tgcLabel}
                      </TableHead>
                      <TableHead colspan={4} class="text-center">
                        conservative
                      </TableHead>
                      <TableHead rowspan={2} class="whitespace-nowrap text-left">
                        tgc vs conservative
                      </TableHead>
                      <Show when={activeCompareBundle()}>
                        {(cmp) => (
                          <TableHead rowspan={2} class="whitespace-nowrap text-left">
                            tgc vs {cmp().id}
                          </TableHead>
                        )}
                      </Show>
                    </TableRow>
                    <TableRow class="hover:bg-transparent">
                      <TableHead>median</TableHead>
                      <TableHead>min</TableHead>
                      <TableHead>max</TableHead>
                      <TableHead>p95</TableHead>
                      <TableHead>median</TableHead>
                      <TableHead>min</TableHead>
                      <TableHead>max</TableHead>
                      <TableHead>p95</TableHead>
                    </TableRow>
                  </TableHeader>
                  <TableBody>
                    <For each={props.data.platforms}>
                      {(p) => {
                        const tgcStats = () => p.tgc[bench.name]?.summary
                        const consStats = () => p.conservative[bench.name]?.summary
                        const tgcMed = () => medianOf(p.tgc, bench.name)
                        const consMed = () => medianOf(p.conservative, bench.name)
                        const other = () => otherPlatformMap().get(p.id)
                        const cmpMed = () => (other() ? medianOf(other()!.tgc, bench.name) : null)
                        const delta = () =>
                          deltaParts(tgcMed(), cmpMed(), bench.higher_is_better)

                        return (
                          <TableRow>
                            <TableCell class="whitespace-nowrap text-left font-medium">
                              {p.label}
                            </TableCell>
                            <TableCell>{fmtNum(tgcStats()?.median, bench.unit)}</TableCell>
                            <TableCell>{fmtNum(tgcStats()?.min, bench.unit)}</TableCell>
                            <TableCell>{fmtNum(tgcStats()?.max, bench.unit)}</TableCell>
                            <TableCell>{fmtNum(tgcStats()?.p95, bench.unit)}</TableCell>
                            <TableCell>{fmtNum(consStats()?.median, bench.unit)}</TableCell>
                            <TableCell>{fmtNum(consStats()?.min, bench.unit)}</TableCell>
                            <TableCell>{fmtNum(consStats()?.max, bench.unit)}</TableCell>
                            <TableCell>{fmtNum(consStats()?.p95, bench.unit)}</TableCell>
                            <TableCell class="whitespace-nowrap text-left font-semibold text-tgc">
                              {ratioText(tgcMed(), consMed(), bench.higher_is_better, bench.name)}
                            </TableCell>
                            <Show when={activeCompareBundle()}>
                              <TableCell class="whitespace-nowrap text-left">
                                <div>{fmtNum(cmpMed(), bench.unit)}</div>
                                <Show
                                  when={delta()}
                                  fallback={<span class="text-muted-foreground">—</span>}
                                >
                                  {(d) => (
                                    <span class="inline-flex flex-wrap items-baseline gap-x-1.5 text-[0.84rem] font-semibold">
                                      <span class="text-foreground">{d().times}</span>
                                      <span class="font-medium text-muted-foreground">
                                        {d().percent}
                                      </span>
                                    </span>
                                  )}
                                </Show>
                              </TableCell>
                            </Show>
                          </TableRow>
                        )
                      }}
                    </For>
                  </TableBody>
                </Table>

                <div class="my-4 flex flex-col gap-3">
                  <For each={props.data.platforms}>
                    {(p) => {
                      const tgcMed = () => medianOf(p.tgc, bench.name)
                      const consMed = () => medianOf(p.conservative, bench.name)
                      const other = () => otherPlatformMap().get(p.id)
                      const cmpMed = () => (other() ? medianOf(other()!.tgc, bench.name) : null)
                      const peak = () => {
                        if (scale() === "section") return sectionPeakVal()
                        const vals = [tgcMed(), consMed()]
                        if (activeCompareBundle() && cmpMed() != null) vals.push(cmpMed())
                        const pos = vals.filter((v): v is number => v != null && v > 0)
                        return pos.length ? Math.max(...pos) : 1
                      }
                      const hasCaveat = () => currentCaveats().length > 0 || cmpCaveat()

                      return (
                        <div
                          class={cn(
                            "grid grid-cols-[minmax(9rem,14.5rem)_minmax(0,1fr)] items-start gap-2.5 rounded-lg border border-border bg-card px-3 py-2.5 max-[800px]:grid-cols-1",
                            hasCaveat() && "bar-pair-caveat"
                          )}
                        >
                          <div class="pt-0.5 text-[0.88rem] font-medium text-foreground">
                            {p.label}
                          </div>
                          <div class="min-w-0">
                            <BarRowLine
                              name="tgc"
                              kind="tgc"
                              version={p.tgc_version || props.data.tgcVersion}
                              value={tgcMed()}
                              unit={bench.unit}
                              peak={peak()}
                              caveat={currentCaveats().length > 0}
                              ratio={ratioText(
                                tgcMed(),
                                consMed(),
                                bench.higher_is_better,
                                bench.name
                              )}
                            />
                            <Show when={activeCompareBundle()}>
                              {(cmp) => (
                                <BarRowLine
                                  name="tgc"
                                  kind="cmp"
                                  version={formatTgcVersion(cmp().id)}
                                  value={cmpMed()}
                                  unit={bench.unit}
                                  peak={peak()}
                                  caveat={cmpCaveat()}
                                  ratio={ratioText(
                                    cmpMed(),
                                    consMed(),
                                    bench.higher_is_better,
                                    bench.name
                                  )}
                                />
                              )}
                            </Show>
                            <BarRowLine
                              name="conservative"
                              kind="cons"
                              version={p.conservative_version}
                              value={consMed()}
                              unit={bench.unit}
                              peak={peak()}
                            />
                          </div>
                        </div>
                      )
                    }}
                  </For>
                </div>

                <h3 class="mt-5 text-[1.05rem] font-semibold">Per-pass breakdown</h3>
                <div class="mt-2 flex flex-col gap-1.5">
                  <For each={props.data.platforms}>
                    {(p) => (
                      <Collapsible class="rounded-lg border border-border bg-card px-3 py-1.5">
                        <CollapsibleTrigger class="group flex w-full items-center gap-2 py-1 text-left text-sm font-semibold text-foreground hover:text-tgc focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring">
                          <ChevronRight class="size-4 shrink-0 transition-transform group-data-[expanded]:rotate-90" />
                          <span>{p.label} — per-pass</span>
                        </CollapsibleTrigger>
                        <CollapsibleContent class="pt-2">
                          <div class="grid grid-cols-[repeat(auto-fit,minmax(min(100%,280px),1fr))] gap-3">
                            <div>
                              <h4 class="mb-1 text-sm font-semibold text-tgc">
                                {props.data.tgcLabel}
                              </h4>
                              <PassBreakdownTable bench={p.tgc[bench.name]} />
                            </div>
                            <div>
                              <h4 class="mb-1 text-sm font-semibold text-cons">
                                {p.conservative_label}
                              </h4>
                              <PassBreakdownTable bench={p.conservative[bench.name]} />
                            </div>
                          </div>
                        </CollapsibleContent>
                      </Collapsible>
                    )}
                  </For>
                </div>
              </section>
            )
          }}
        </For>

        <section class="mt-10">
          <h2 class="text-[1.35rem] font-bold tracking-tight">Environment</h2>
          <Table>
            <TableHeader>
              <TableRow class="hover:bg-transparent">
                <TableHead class="text-left">Platform</TableHead>
                <TableHead class="text-left">Compiler version</TableHead>
                <TableHead class="text-left">Commit</TableHead>
                <TableHead class="text-left">Collected at (UTC)</TableHead>
                <TableHead class="text-left">Emulated</TableHead>
                <TableHead class="text-left">Job</TableHead>
              </TableRow>
            </TableHeader>
            <TableBody>
              <For each={props.data.platforms}>
                {(p) => (
                  <TableRow>
                    <TableCell class="whitespace-nowrap text-left font-medium">{p.label}</TableCell>
                    <TableCell class="text-left">{p.compiler_version}</TableCell>
                    <TableCell class="whitespace-nowrap text-left">
                      <code>{(p.commit || props.data.commit).slice(0, 12)}</code>
                    </TableCell>
                    <TableCell class="whitespace-nowrap text-left">{p.generated_at}</TableCell>
                    <TableCell class="text-left">{p.emulated ? "yes" : "no"}</TableCell>
                    <TableCell class="whitespace-nowrap text-left">{p.job}</TableCell>
                  </TableRow>
                )}
              </For>
            </TableBody>
          </Table>
        </section>
      </main>

      <footer class="mx-auto w-full max-w-[1100px] px-5 pb-8 pt-6 text-sm text-muted-foreground">
        <p>
          Suite: <code>dub run --config=benchmark</code> in{" "}
          <a href={props.data.repoUrl} class="tgc-link">
            dlang-supplemental/tgc
          </a>
          . Each collector is measured with the same binary, 1 warmup pass and 5 timed passes. Raw
          data:{" "}
          <a href="results.json" class="tgc-link">
            results.json
          </a>
          .
        </p>
      </footer>
    </div>
  )
}
