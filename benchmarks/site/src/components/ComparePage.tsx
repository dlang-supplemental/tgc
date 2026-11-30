import { For, Show, createEffect, createMemo, createSignal, onMount } from "solid-js"

import { ThemeToggle } from "~/components/ThemeToggle"
import { Badge } from "~/components/ui/badge"
import { Button } from "~/components/ui/button"
import { Callout } from "~/components/ui/callout"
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
import { caveatsFor, fmtNum, medianOf, ratioText } from "~/lib/format"
import type { Caveat, ComparePageData, CompareSeries } from "~/lib/types"
import { cn } from "~/lib/utils"

type ScaleMode = "item" | "section"

interface SeriesPalette {
  text: string
  bar: string
}

const PALETTE_SLOTS: SeriesPalette[] = [
  { text: "text-tgc", bar: "bg-tgc-bar" },
  { text: "text-cmp", bar: "bg-cmp-bar" },
  { text: "text-cons", bar: "bg-cons-bar" },
  { text: "text-s3", bar: "bg-s3-bar" },
  { text: "text-s4", bar: "bg-s4-bar" },
  { text: "text-s5", bar: "bg-s5-bar" }
]

function paletteForSeries(series: CompareSeries, indexInSelection: number): SeriesPalette {
  if (series.gc === "conservative" && indexInSelection < PALETTE_SLOTS.length) {
    return PALETTE_SLOTS[2]
  }
  return PALETTE_SLOTS[indexInSelection % PALETTE_SLOTS.length]
}

function SeriesWhoLabel(props: {
  series: CompareSeries
  platformGcVersion?: string
  textClass: string
  class?: string
}) {
  const isInline = () => props.series.gc === "tgc"
  const subLabel = () => {
    if (isInline()) return props.series.versionLabel
    if (props.platformGcVersion) return `${props.platformGcVersion} · ${props.series.runVersion}`
    return props.series.versionLabel
  }

  return (
    <span class={cn("block min-w-0 text-[0.76rem] font-semibold leading-tight", props.textClass, props.class)}>
      <span>{props.series.gcLabel}</span>
      <Show when={subLabel()}>
        <span
          class={
            isInline()
              ? "ml-1 inline whitespace-nowrap text-[0.72rem] font-medium opacity-90"
              : "block break-words text-[0.68rem] font-medium opacity-90"
          }
        >
          {subLabel()}
        </span>
      </Show>
    </span>
  )
}

export function ComparePage(props: { data: ComparePageData }) {
  const seriesById = createMemo(() => new Map(props.data.series.map((s) => [s.id, s])))

  const [selectedIds, setSelectedIds] = createSignal<string[]>(
    props.data.defaultSelected.length
      ? props.data.defaultSelected
      : props.data.series.slice(0, 2).map((s) => s.id)
  )
  const [baselineId, setBaselineId] = createSignal<string>(props.data.defaultBaseline)
  const [scale, setScale] = createSignal<ScaleMode>("item")
  const [osFilter, setOsFilter] = createSignal<string>("all")
  const [compilerFilter, setCompilerFilter] = createSignal<string>("all")
  const [archFilter, setArchFilter] = createSignal<string>("all")
  const [sharedOnly, setSharedOnly] = createSignal<boolean>(false)
  const [hydratedUrl, setHydratedUrl] = createSignal(false)

  // Read shareable query params on client mount (?series=a,b&baseline=b)
  onMount(() => {
    try {
      const params = new URLSearchParams(window.location.search)
      const rawSeries = params.get("series")
      if (rawSeries) {
        const valid = rawSeries
          .split(",")
          .map((s) => s.trim())
          .filter((id) => seriesById().has(id))
        if (valid.length) setSelectedIds(Array.from(new Set(valid)))
      }
      const rawBase = params.get("baseline")
      if (rawBase && seriesById().has(rawBase)) {
        setBaselineId(rawBase)
      }
    } catch {
      // ignore URL parsing issues
    }
    setHydratedUrl(true)
  })

  createEffect(() => {
    const sel = selectedIds()
    if (!sel.includes(baselineId()) && sel.length) {
      setBaselineId(sel[sel.length - 1])
    }
  })

  createEffect(() => {
    if (!hydratedUrl() || typeof window === "undefined") return
    try {
      const params = new URLSearchParams(window.location.search)
      params.set("series", selectedIds().join(","))
      if (baselineId()) params.set("baseline", baselineId())
      const nextUrl = `${window.location.pathname}?${params.toString()}`
      window.history.replaceState(null, "", nextUrl)
    } catch {
      // ignore history errors
    }
  })

  const gcGroups = createMemo(() => {
    const grouped = new Map<string, CompareSeries[]>()
    for (const s of props.data.series) {
      if (!grouped.has(s.gc)) grouped.set(s.gc, [])
      grouped.get(s.gc)!.push(s)
    }
    return Array.from(grouped.entries()).map(([gc, items]) => ({ gc, items }))
  })

  const selectedSeries = createMemo(() =>
    selectedIds()
      .map((id) => seriesById().get(id))
      .filter((s): s is CompareSeries => Boolean(s))
  )

  const paletteMap = createMemo(() => {
    const map = new Map<string, SeriesPalette>()
    const sel = selectedSeries()
    let nonConsIdx = 0
    for (const s of sel) {
      if (s.gc === "conservative" && !Array.from(map.values()).includes(PALETTE_SLOTS[2])) {
        map.set(s.id, PALETTE_SLOTS[2])
      } else {
        const nonConsPalette = [
          PALETTE_SLOTS[0],
          PALETTE_SLOTS[1],
          PALETTE_SLOTS[3],
          PALETTE_SLOTS[4],
          PALETTE_SLOTS[5],
          PALETTE_SLOTS[2]
        ]
        map.set(s.id, nonConsPalette[nonConsIdx % nonConsPalette.length])
        nonConsIdx++
      }
    }
    return map
  })

  const getPalette = (s: CompareSeries, fallbackIdx = 0): SeriesPalette =>
    paletteMap().get(s.id) ?? paletteForSeries(s, fallbackIdx)

  const toggleSeries = (id: string) => {
    setSelectedIds((prev) => {
      if (prev.includes(id)) {
        if (prev.length <= 1) return prev
        return prev.filter((x) => x !== id)
      }
      return [...prev, id]
    })
  }

  const allOs = createMemo(() => Array.from(new Set(props.data.platforms.map((p) => p.os))))
  const allCompilers = createMemo(() =>
    Array.from(new Set(props.data.platforms.map((p) => p.compiler)))
  )
  const allArches = createMemo(() => Array.from(new Set(props.data.platforms.map((p) => p.arch))))

  const filteredPlatforms = createMemo(() => {
    const sel = selectedSeries()
    return props.data.platforms.filter((p) => {
      if (osFilter() !== "all" && p.os !== osFilter()) return false
      if (compilerFilter() !== "all" && p.compiler !== compilerFilter()) return false
      if (archFilter() !== "all" && p.arch !== archFilter()) return false
      const presentCount = sel.filter((s) => Boolean(s.byPlatform[p.id])).length
      if (presentCount === 0) return false
      if (sharedOnly() && sel.length > 1 && presentCount < 2) return false
      return true
    })
  })

  const baselineSeries = createMemo(() => seriesById().get(baselineId()) ?? selectedSeries()[0] ?? null)

  const seriesCaveats = (series: CompareSeries, benchName: string): Caveat[] =>
    caveatsFor(props.data.caveats, series.runVersion, benchName, series.gc)

  const sectionCaveats = (benchName: string): Caveat[] => {
    const seen = new Set<string>()
    const out: Caveat[] = []
    for (const s of selectedSeries()) {
      for (const c of seriesCaveats(s, benchName)) {
        if (!seen.has(c.id)) {
          seen.add(c.id)
          out.push(c)
        }
      }
    }
    return out
  }

  const benchSectionPeak = (benchName: string): number => {
    let peak = 0
    for (const p of filteredPlatforms()) {
      for (const s of selectedSeries()) {
        const v = medianOf(s.byPlatform[p.id]?.benches, benchName)
        if (v != null && v > peak) peak = v
      }
    }
    return peak || 1
  }

  return (
    <div class="flex min-h-svh flex-col">
      <header class="tgc-header py-8">
        <div class="mx-auto grid max-w-[1100px] grid-cols-[minmax(0,1fr)_auto] items-start gap-4 px-5">
          <div class="min-w-0">
            <h1 class="m-0 text-[1.9rem] font-bold tracking-tight">Compare GCs &amp; versions</h1>
            <p class="tgc-header-muted mt-1.5 text-[0.98rem]">
              Compare any combination of GC implementations, versions, compilers, and operating
              systems on one page.
            </p>
            <div class="tgc-header-muted mt-3 flex flex-wrap gap-x-5 gap-y-1.5 text-[0.9rem]">
              <span>
                <a href={props.data.versionsHref}>All versions</a>
              </span>
              <span>
                <a href={`../${props.data.current}/`}>Latest snapshot ({props.data.current})</a>
              </span>
              <span>
                <a href="../versions.json">versions.json</a>
              </span>
            </div>
          </div>
          <ThemeToggle />
        </div>
      </header>

      <div
        class="tgc-controls sticky top-0 z-30 border-b border-border py-3 backdrop-blur-md max-[800px]:static"
        role="region"
        aria-label="Comparison controls"
      >
        <div class="mx-auto flex max-w-[1100px] flex-col gap-3 px-5">
          <div class="flex flex-wrap items-start justify-between gap-3">
            <div class="flex flex-wrap items-center gap-x-4 gap-y-2">
              <For each={gcGroups()}>
                {(group) => (
                  <div class="flex flex-wrap items-center gap-1.5">
                    <span class="text-xs font-bold uppercase tracking-wider text-muted-foreground">
                      {group.gc}
                    </span>
                    <For each={group.items}>
                      {(s) => {
                        const active = () => selectedIds().includes(s.id)
                        const pal = () => getPalette(s)
                        return (
                          <Button
                            type="button"
                            size="sm"
                            variant={active() ? "secondary" : "outline"}
                            aria-pressed={active()}
                            onClick={() => toggleSeries(s.id)}
                            class={cn(
                              "h-8 gap-1.5 px-2.5 text-xs font-semibold",
                              active()
                                ? "border-primary bg-secondary text-foreground ring-1 ring-primary/40"
                                : "text-muted-foreground opacity-80 hover:opacity-100"
                            )}
                          >
                            <span
                              class={cn(
                                "inline-block size-2.5 rounded-[2px]",
                                active() ? pal().bar : "bg-muted-foreground/40"
                              )}
                            />
                            <span>{s.versionLabel}</span>
                          </Button>
                        )
                      }}
                    </For>
                  </div>
                )}
              </For>
            </div>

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
          </div>

          <div class="flex flex-wrap items-center gap-x-4 gap-y-2 border-t border-border/60 pt-2.5">
            <div class="flex items-center gap-2">
              <span class="text-xs font-semibold text-muted-foreground">Baseline</span>
              <Select
                options={selectedSeries().map((s) => s.id)}
                value={baselineId()}
                onChange={(val) => {
                  if (val) setBaselineId(val)
                }}
                itemComponent={(itemProps) => (
                  <SelectItem item={itemProps.item}>
                    {seriesById().get(itemProps.item.rawValue)?.label ?? itemProps.item.rawValue}
                  </SelectItem>
                )}
              >
                <SelectTrigger id="baseline-select" aria-label="Baseline series" class="h-9 min-w-[10.5rem]">
                  <SelectValue<string>>
                    {(state) => seriesById().get(state.selectedOption())?.label ?? state.selectedOption()}
                  </SelectValue>
                </SelectTrigger>
                <SelectContent />
              </Select>
            </div>

            <div class="flex flex-wrap items-center gap-2">
              <span class="text-xs font-semibold text-muted-foreground">OS</span>
              <Select
                options={["all", ...allOs()]}
                value={osFilter()}
                onChange={(v) => v && setOsFilter(v)}
                itemComponent={(itemProps) => (
                  <SelectItem item={itemProps.item}>
                    {itemProps.item.rawValue === "all" ? "All OS" : itemProps.item.rawValue}
                  </SelectItem>
                )}
              >
                <SelectTrigger id="filter-os" aria-label="Filter by OS" class="h-9 min-w-[6.5rem]">
                  <SelectValue<string>>
                    {(state) => (state.selectedOption() === "all" ? "All OS" : state.selectedOption())}
                  </SelectValue>
                </SelectTrigger>
                <SelectContent />
              </Select>

              <span class="text-xs font-semibold text-muted-foreground">Compiler</span>
              <Select
                options={["all", ...allCompilers()]}
                value={compilerFilter()}
                onChange={(v) => v && setCompilerFilter(v)}
                itemComponent={(itemProps) => (
                  <SelectItem item={itemProps.item}>
                    {itemProps.item.rawValue === "all"
                      ? "All compilers"
                      : itemProps.item.rawValue.toUpperCase()}
                  </SelectItem>
                )}
              >
                <SelectTrigger
                  id="filter-compiler"
                  aria-label="Filter by compiler"
                  class="h-9 min-w-[7.5rem]"
                >
                  <SelectValue<string>>
                    {(state) =>
                      state.selectedOption() === "all"
                        ? "All compilers"
                        : state.selectedOption().toUpperCase()
                    }
                  </SelectValue>
                </SelectTrigger>
                <SelectContent />
              </Select>

              <Show when={allArches().length > 1}>
                <span class="text-xs font-semibold text-muted-foreground">Arch</span>
                <Select
                  options={["all", ...allArches()]}
                  value={archFilter()}
                  onChange={(v) => v && setArchFilter(v)}
                  itemComponent={(itemProps) => (
                    <SelectItem item={itemProps.item}>
                      {itemProps.item.rawValue === "all" ? "All arches" : itemProps.item.rawValue}
                    </SelectItem>
                  )}
                >
                  <SelectTrigger id="filter-arch" aria-label="Filter by arch" class="h-9 min-w-[6.5rem]">
                    <SelectValue<string>>
                      {(state) =>
                        state.selectedOption() === "all" ? "All arches" : state.selectedOption()
                      }
                    </SelectValue>
                  </SelectTrigger>
                  <SelectContent />
                </Select>
              </Show>
            </div>

            <Switch
              checked={sharedOnly()}
              onChange={(checked) => setSharedOnly(checked)}
              class="inline-flex items-center gap-2"
            >
              <SwitchControl id="shared-platforms-toggle">
                <SwitchThumb />
              </SwitchControl>
              <SwitchLabel>Shared platforms only</SwitchLabel>
            </Switch>
          </div>
        </div>
      </div>

      <main class="mx-auto w-full max-w-[1100px] flex-1 px-5 py-5">
        <div
          class="mb-4 flex flex-wrap items-center gap-x-5 gap-y-1.5 text-[0.88rem]"
          aria-label="Selected series legend"
        >
          <For each={selectedSeries()}>
            {(s, idx) => (
              <span class="inline-flex items-center gap-1.5">
                <span class={cn("inline-block size-3.5 rounded-[2px]", getPalette(s, idx()).bar)} />
                <span class="font-medium">{s.label}</span>
                <Show when={baselineSeries()?.id === s.id}>
                  <Badge variant="secondary" class="px-1.5 py-0 text-[0.7rem]">
                    baseline
                  </Badge>
                </Show>
              </span>
            )}
          </For>
          <span class="text-xs text-muted-foreground">
            ({filteredPlatforms().length}{" "}
            {filteredPlatforms().length === 1 ? "platform/compiler row" : "platform/compiler rows"})
          </span>
        </div>

        <Show
          when={filteredPlatforms().length > 0}
          fallback={
            <Callout variant="info">
              No platform/compiler rows match the current filter combination. Clear a filter or turn
              off <strong>Shared platforms only</strong> to see all available rows.
            </Callout>
          }
        >
          <For each={props.data.benches}>
            {(bench) => {
              const caveats = createMemo(() => sectionCaveats(bench.name))
              const secPeak = createMemo(() => benchSectionPeak(bench.name))

              return (
                <section
                  id={bench.name}
                  data-bench={bench.name}
                  class={cn(
                    "mt-8 first:mt-2",
                    caveats().length > 0 && "caveat-section -mx-2.5 rounded-xl px-2.5 pb-2 pt-1.5"
                  )}
                >
                  <h2 class="flex flex-wrap items-center gap-2 text-[1.35rem] font-bold tracking-tight">
                    <span>{bench.title}</span>
                    <For each={caveats()}>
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

                  <For each={caveats()}>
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
                    {bench.higher_is_better ? "higher is better" : "lower is better"}. Multipliers
                    are relative to{" "}
                    <strong>{baselineSeries()?.label ?? "selected baseline"}</strong>.
                  </p>

                  <Table>
                    <TableHeader>
                      <TableRow class="hover:bg-transparent">
                        <TableHead class="whitespace-nowrap text-left">Platform / Compiler</TableHead>
                        <For each={selectedSeries()}>
                          {(s, idx) => (
                            <TableHead class="whitespace-nowrap text-left">
                              <span class="inline-flex items-center gap-1.5">
                                <span
                                  class={cn(
                                    "inline-block size-2.5 rounded-[2px]",
                                    getPalette(s, idx()).bar
                                  )}
                                />
                                <span>{s.label}</span>
                                <Show when={baselineSeries()?.id === s.id}>
                                  <span class="text-[0.72rem] font-normal text-muted-foreground">
                                    (base)
                                  </span>
                                </Show>
                              </span>
                            </TableHead>
                          )}
                        </For>
                      </TableRow>
                    </TableHeader>
                    <TableBody>
                      <For each={filteredPlatforms()}>
                        {(p) => {
                          const base = () => baselineSeries()
                          const baseMed = () =>
                            base() ? medianOf(base()!.byPlatform[p.id]?.benches, bench.name) : null

                          return (
                            <TableRow>
                              <TableCell class="whitespace-nowrap text-left font-medium">
                                {p.label}
                              </TableCell>
                              <For each={selectedSeries()}>
                                {(s, idx) => {
                                  const entry = () => s.byPlatform[p.id]
                                  const med = () => medianOf(entry()?.benches, bench.name)
                                  const isBase = () => base()?.id === s.id
                                  const ratio = () =>
                                    isBase()
                                      ? ""
                                      : ratioText(med(), baseMed(), bench.higher_is_better, bench.name)
                                  const pal = () => getPalette(s, idx())

                                  return (
                                    <TableCell class="whitespace-nowrap text-left align-top">
                                      <Show
                                        when={med() != null}
                                        fallback={<span class="text-muted-foreground">—</span>}
                                      >
                                        <div class={cn("font-semibold", pal().text)}>
                                          {fmtNum(med(), bench.unit)}
                                        </div>
                                        <Show when={ratio() && ratio() !== "—"}>
                                          <div class="text-[0.78rem] font-semibold text-foreground">
                                            {ratio()}
                                          </div>
                                        </Show>
                                        <Show when={s.gc !== "tgc" && entry()?.gcVersion}>
                                          <div class="text-[0.72rem] text-muted-foreground">
                                            {entry()!.gcVersion}
                                          </div>
                                        </Show>
                                      </Show>
                                    </TableCell>
                                  )
                                }}
                              </For>
                            </TableRow>
                          )
                        }}
                      </For>
                    </TableBody>
                  </Table>

                  <div class="my-4 flex flex-col gap-3">
                    <For each={filteredPlatforms()}>
                      {(p) => {
                        const base = () => baselineSeries()
                        const baseMed = () =>
                          base() ? medianOf(base()!.byPlatform[p.id]?.benches, bench.name) : null
                        const itemPeak = () => {
                          const vals = selectedSeries()
                            .map((s) => medianOf(s.byPlatform[p.id]?.benches, bench.name))
                            .filter((v): v is number => v != null && v > 0)
                          return vals.length ? Math.max(...vals) : 1
                        }
                        const peak = () => (scale() === "section" ? secPeak() : itemPeak())
                        const pairHasCaveat = () =>
                          selectedSeries().some(
                            (s) => s.byPlatform[p.id] && seriesCaveats(s, bench.name).length > 0
                          )

                        return (
                          <div
                            class={cn(
                              "grid grid-cols-[minmax(9rem,14.5rem)_minmax(0,1fr)] items-start gap-2.5 rounded-lg border border-border bg-card px-3 py-2.5 max-[800px]:grid-cols-1",
                              pairHasCaveat() && "bar-pair-caveat"
                            )}
                          >
                            <div class="pt-0.5 text-[0.88rem] font-medium text-foreground">
                              {p.label}
                            </div>
                            <div class="min-w-0">
                              <For each={selectedSeries()}>
                                {(s, idx) => {
                                  const entry = () => s.byPlatform[p.id]
                                  const val = () => medianOf(entry()?.benches, bench.name)
                                  const pal = () => getPalette(s, idx())
                                  const isBase = () => base()?.id === s.id
                                  const ratio = () =>
                                    isBase()
                                      ? "baseline"
                                      : ratioText(
                                          val(),
                                          baseMed(),
                                          bench.higher_is_better,
                                          bench.name
                                        )
                                  const widthPct = () => {
                                    const v = val()
                                    if (v == null || !Number.isFinite(v)) return 0
                                    return peak() > 0
                                      ? Math.max(2, Math.min(100, (v / peak()) * 100))
                                      : 2
                                  }
                                  const isConfounded = () => seriesCaveats(s, bench.name).length > 0

                                  return (
                                    <div class="bar-row-grid my-1">
                                      <SeriesWhoLabel
                                        series={s}
                                        platformGcVersion={entry()?.gcVersion}
                                        textClass={pal().text}
                                        class="bar-who"
                                      />
                                      <div class="bar-track min-h-[1.15rem] flex-1 overflow-hidden rounded bg-bar-track">
                                        <Show when={val() != null}>
                                          <span
                                            class={cn(
                                              "block min-h-[1.15rem]",
                                              pal().bar,
                                              isConfounded() && "bar-caveat-stripe"
                                            )}
                                            style={{ width: `${widthPct().toFixed(1)}%` }}
                                          />
                                        </Show>
                                      </div>
                                      <span
                                        class={cn(
                                          "bar-val min-w-[5rem] whitespace-nowrap text-right text-[0.8rem] tabular-nums",
                                          val() == null ? "text-muted-foreground" : "text-foreground"
                                        )}
                                      >
                                        {val() == null ? "no data" : fmtNum(val(), bench.unit)}
                                      </span>
                                      <div
                                        class={cn(
                                          "bar-ratio min-h-[1.15rem] whitespace-nowrap text-left text-[0.82rem] font-semibold leading-snug",
                                          isBase() ? "text-muted-foreground" : "text-tgc"
                                        )}
                                      >
                                        {ratio() !== "—" ? ratio() : ""}
                                      </div>
                                    </div>
                                  )
                                }}
                              </For>
                            </div>
                          </div>
                        )
                      }}
                    </For>
                  </div>
                </section>
              )
            }}
          </For>
        </Show>
      </main>

      <footer class="mx-auto w-full max-w-[1100px] px-5 pb-8 pt-6 text-sm text-muted-foreground">
        <p>
          Suite: <code>dub run --config=benchmark</code> in{" "}
          <a href={props.data.repoUrl} class="tgc-link">
            dlang-supplemental/tgc
          </a>
          . Need version-specific release notes or per-pass breakdowns? Visit{" "}
          <a href={props.data.versionsHref} class="tgc-link">
            all versions
          </a>
          .
        </p>
      </footer>
    </div>
  )
}
