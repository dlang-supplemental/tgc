import { generateHydrationScript, renderToString } from "solid-js/web"

import { App } from "./App"
import { THEME_INIT_SCRIPT } from "./lib/theme"
import type { PageData } from "./lib/types"

export function renderPage(data: PageData): { html: string; hydrationScript: string; themeScript: string } {
  const html = renderToString(() => <App data={data} />)
  return {
    html,
    hydrationScript: generateHydrationScript(),
    themeScript: THEME_INIT_SCRIPT
  }
}
