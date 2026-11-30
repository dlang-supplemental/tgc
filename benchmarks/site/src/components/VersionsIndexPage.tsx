import { For, Show } from "solid-js"

import { ThemeToggle } from "~/components/ThemeToggle"
import { Badge } from "~/components/ui/badge"
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from "~/components/ui/table"
import type { IndexPageData } from "~/lib/types"

export function VersionsIndexPage(props: { data: IndexPageData }) {
  return (
    <div class="flex min-h-svh flex-col">
      <header class="tgc-header py-8">
        <div class="mx-auto grid max-w-[1100px] grid-cols-[minmax(0,1fr)_auto] items-start gap-4 px-5">
          <div class="min-w-0">
            <h1 class="m-0 text-[1.9rem] font-bold tracking-tight">
              tgc benchmark reports by version
            </h1>
            <p class="tgc-header-muted mt-1.5 text-[0.98rem]">
              Each version keeps its own report, so a new run never overwrites an earlier one.
            </p>
          </div>
          <ThemeToggle />
        </div>
      </header>

      <main class="mx-auto w-full max-w-[1100px] flex-1 px-5 py-6">
        <p class="mb-4 text-[0.96rem] leading-relaxed text-foreground">
          Open the{" "}
          <a href={`${props.data.current}/`} class="tgc-link font-semibold">
            latest report ({props.data.current})
          </a>{" "}
          or pick any saved version below. Every report page can compare itself with another saved
          version and switch between per-item and section-normalized bar scales.
        </p>

        <Table class="versions-index [&_td]:px-2 [&_th]:px-2">
          <TableHeader>
            <TableRow class="hover:bg-transparent">
              <TableHead class="whitespace-nowrap text-left">Version</TableHead>
              <TableHead class="whitespace-nowrap text-left">tgc</TableHead>
              <TableHead class="text-left leading-tight">
                conservative
                <span class="block text-[0.76rem] font-normal text-muted-foreground">
                  (druntime)
                </span>
              </TableHead>
              <TableHead class="whitespace-nowrap text-left">Release</TableHead>
              <TableHead class="whitespace-nowrap text-left">Changelog</TableHead>
              <TableHead class="whitespace-nowrap text-left">Commit</TableHead>
              <TableHead class="whitespace-nowrap text-left">Generated (UTC)</TableHead>
              <TableHead class="text-left">What changed</TableHead>
              <TableHead class="whitespace-nowrap text-left">Raw data</TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            <For each={props.data.versions}>
              {(entry) => {
                const isLatest = () => entry.id === props.data.current
                const shortCommit = () => (entry.commit || "").slice(0, 7)
                return (
                  <TableRow>
                    <TableCell class="whitespace-nowrap text-left align-top">
                      <a href={`${entry.id}/`} class="tgc-link font-semibold">
                        {entry.id}
                      </a>
                      <Show when={isLatest()}>
                        {" "}
                        <Badge variant="secondary" class="ml-1 font-medium">
                          latest
                        </Badge>
                      </Show>
                    </TableCell>
                    <TableCell class="whitespace-nowrap text-left align-top">
                      <code class="text-[0.84rem]">{entry.tgc_label || entry.tgc_version || entry.id}</code>
                    </TableCell>
                    <TableCell class="whitespace-nowrap text-left align-top">
                      <Show
                        when={entry.conservative_versions?.length}
                        fallback={
                          <code class="text-[0.84rem]">
                            {entry.conservative_label || "conservative (unknown version)"}
                          </code>
                        }
                      >
                        <div class="flex flex-col gap-0.5">
                          <For each={entry.conservative_versions}>
                            {(ver) => <code class="text-[0.84rem]">{ver}</code>}
                          </For>
                        </div>
                      </Show>
                    </TableCell>
                    <TableCell class="whitespace-nowrap text-left align-top">
                      <Show
                        when={entry.release_url}
                        fallback={<code class="text-[0.84rem]">{entry.release_tag || entry.id}</code>}
                      >
                        <a href={entry.release_url} class="tgc-link">
                          <code class="text-[0.84rem]">{entry.release_tag || entry.id}</code>
                        </a>
                      </Show>
                    </TableCell>
                    <TableCell class="whitespace-nowrap text-left align-top">
                      <Show when={entry.changelog_url} fallback="—">
                        <a href={entry.changelog_url} class="tgc-link">
                          changelog
                        </a>
                      </Show>
                    </TableCell>
                    <TableCell class="whitespace-nowrap text-left align-top">
                      <code class="text-[0.84rem]">{shortCommit() || "—"}</code>
                    </TableCell>
                    <TableCell class="whitespace-nowrap text-left align-top">
                      {entry.generated_at || "—"}
                    </TableCell>
                    <TableCell class="min-w-[12rem] text-left align-top text-[0.86rem] leading-snug">
                      {entry.summary || "—"}
                    </TableCell>
                    <TableCell class="whitespace-nowrap text-left align-top">
                      <a href={`${entry.id}/results.json`} class="tgc-link">
                        results.json
                      </a>
                    </TableCell>
                  </TableRow>
                )
              }}
            </For>
          </TableBody>
        </Table>
      </main>

      <footer class="mx-auto w-full max-w-[1100px] px-5 pb-8 pt-2 text-sm text-muted-foreground">
        <p>
          Suite: <code>dub run --config=benchmark</code> in{" "}
          <a href={props.data.repoUrl} class="tgc-link">
            dlang-supplemental/tgc
          </a>
          . Index JSON:{" "}
          <a href="versions.json" class="tgc-link">
            versions.json
          </a>
          .
        </p>
      </footer>
    </div>
  )
}
