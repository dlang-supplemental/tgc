import { Match, Switch } from "solid-js"

import { ComparePage } from "~/components/ComparePage"
import { ReportPage } from "~/components/ReportPage"
import { VersionsIndexPage } from "~/components/VersionsIndexPage"
import type { PageData } from "~/lib/types"

export function App(props: { data: PageData }) {
  return (
    <Switch>
      <Match when={props.data.kind === "index"}>
        <VersionsIndexPage data={props.data as Extract<PageData, { kind: "index" }>} />
      </Match>
      <Match when={props.data.kind === "report"}>
        <ReportPage data={props.data as Extract<PageData, { kind: "report" }>} />
      </Match>
      <Match when={props.data.kind === "compare"}>
        <ComparePage data={props.data as Extract<PageData, { kind: "compare" }>} />
      </Match>
    </Switch>
  )
}
