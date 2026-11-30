import { ArrowRight } from "lucide-solid"
import { For, Show } from "solid-js"

import { ThemeToggle } from "~/components/ThemeToggle"
import { Badge } from "~/components/ui/badge"
import { buttonVariants } from "~/components/ui/button"
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from "~/components/ui/table"
import type { IndexPageData } from "~/lib/types"
import { cn } from "~/lib/utils"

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
              Each release keeps its own snapshot. Use the comparator to evaluate GCs, versions, and
              compilers side by side.
            </p>
          </div>
          <ThemeToggle />
        </div>
      </header>

      <main class="mx-auto w-full max-w-[1100px] flex-1 px-5 py-6">
        <div class="mb-5 flex flex-wrap items-center justify-between gap-3">
          <p class="m-0 max-w-2xl text-[0.96rem] leading-relaxed text-foreground">
            Open a version snapshot below (latest:{" "}
            <a href={`${props.data.current}/`} class="tgc-link font-semibold">
              {props.data.current}
            </a>
            ) or compare combinations across GCs, versions, and compilers in one place.
          </p>
          <a
            href={props.data.compareHref}
            class={cn(buttonVariants({ variant: "default", size: "default" }), "no-underline")}
          >
            <span>Compare GCs &amp; versions</span>
            <ArrowRight class="size-4" aria-hidden="true" />
          </a>
        </div>

        <Table class="versions-index">
          <TableHeader>
            <TableRow class="hover:bg-transparent">
              <TableHead class="whitespace-nowrap text-left">Version</TableHead>
              <TableHead class="whitespace-nowrap text-left">GCs</TableHead>
              <TableHead class="whitespace-nowrap text-left">Release</TableHead>
              <TableHead class="whitespace-nowrap text-left">Changelog</TableHead>
              <TableHead class="text-left">What changed</TableHead>
              <TableHead class="whitespace-nowrap text-left">Generated (UTC)</TableHead>
              <TableHead class="whitespace-nowrap text-left">Raw data</TableHead>
            </TableRow>
          </TableHeader>
          <TableBody>
            <For each={props.data.versions}>
              {(entry) => {
                const isLatest = () => entry.id === props.data.current
                const gcGroups = () =>
                  entry.gcs?.length
                    ? entry.gcs
                    : [
                        { name: "tgc", versions: [entry.tgc_version || entry.id] },
                        {
                          name: "conservative",
                          versions: entry.conservative_versions?.length
                            ? entry.conservative_versions
                            : ["unknown version"]
                        }
                      ]

                return (
                  <TableRow>
                    <TableCell class="whitespace-nowrap text-left align-top">
                      <div class="flex flex-col items-start gap-1">
                        <a href={`${entry.id}/`} class="tgc-link font-semibold">
                          {entry.id}
                        </a>
                        <Show when={isLatest()}>
                          <Badge variant="secondary" class="px-1.5 py-0 text-[0.7rem] font-medium">
                            latest
                          </Badge>
                        </Show>
                      </div>
                    </TableCell>

                    <TableCell class="text-left align-top">
                      <table class="w-full border-collapse text-[0.82rem]">
                        <tbody>
                          <For each={gcGroups()}>
                            {(group, idx) => (
                              <tr class={idx() > 0 ? "border-t border-border/60" : undefined}>
                                <th
                                  scope="row"
                                  class={cn(
                                    "whitespace-nowrap py-1 pr-3 text-left align-top font-semibold",
                                    group.name === "tgc"
                                      ? "text-tgc"
                                      : group.name === "conservative"
                                        ? "text-cons"
                                        : "text-cmp"
                                  )}
                                >
                                  {group.name}
                                </th>
                                <td class="whitespace-nowrap py-1 text-left align-top">
                                  <div class="flex flex-col gap-0.5">
                                    <For each={group.versions}>
                                      {(ver) => <code class="text-[0.8rem]">{ver}</code>}
                                    </For>
                                  </div>
                                </td>
                              </tr>
                            )}
                          </For>
                        </tbody>
                      </table>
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

                    <TableCell class="min-w-[14rem] text-left align-top text-[0.88rem] leading-snug">
                      {entry.summary || "—"}
                    </TableCell>

                    <TableCell class="whitespace-nowrap text-left align-top text-[0.82rem] text-muted-foreground">
                      {entry.generated_at || "—"}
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
