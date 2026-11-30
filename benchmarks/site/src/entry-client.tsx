import { hydrate, render } from "solid-js/web"

import "./index.css"
import { App } from "./App"
import type { PageData } from "./lib/types"

const root = document.getElementById("root")
const dataEl = document.getElementById("tgc-page-data")

if (root && dataEl?.textContent) {
  const data = JSON.parse(dataEl.textContent) as PageData
  if (root.hasChildNodes()) {
    hydrate(() => <App data={data} />, root)
  } else {
    render(() => <App data={data} />, root)
  }
}
