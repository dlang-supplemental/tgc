import { createSignal, onCleanup, onMount } from "solid-js"

export type ThemeChoice = "light" | "dark"

export const THEME_STORAGE_KEY = "tgc-bench-theme"

export const THEME_INIT_SCRIPT = `(function(){try{var t=localStorage.getItem(${JSON.stringify(THEME_STORAGE_KEY)});var dark=t==="dark"||(t!=="light"&&window.matchMedia("(prefers-color-scheme: dark)").matches);var r=document.documentElement;r.classList.toggle("dark",dark);r.dataset.kbTheme=dark?"dark":"light";}catch(e){}})();`

function systemIsDark(): boolean {
  if (typeof window === "undefined") return false
  return window.matchMedia("(prefers-color-scheme: dark)").matches
}

function readStored(): ThemeChoice | null {
  try {
    const raw = localStorage.getItem(THEME_STORAGE_KEY)
    if (raw === "light" || raw === "dark") return raw
  } catch {
    // ignore storage errors
  }
  return null
}

function applyDomTheme(choice: ThemeChoice) {
  const root = document.documentElement
  root.classList.toggle("dark", choice === "dark")
  root.dataset.kbTheme = choice
}

export function createTheme() {
  const [theme, setThemeSignal] = createSignal<ThemeChoice>("light")

  onMount(() => {
    const initial = readStored() ?? (systemIsDark() ? "dark" : "light")
    setThemeSignal(initial)
    applyDomTheme(initial)

    const media = window.matchMedia("(prefers-color-scheme: dark)")
    const onSystemChange = () => {
      try {
        localStorage.removeItem(THEME_STORAGE_KEY)
      } catch {
        // ignore
      }
      const next: ThemeChoice = media.matches ? "dark" : "light"
      setThemeSignal(next)
      applyDomTheme(next)
    }
    media.addEventListener("change", onSystemChange)
    onCleanup(() => media.removeEventListener("change", onSystemChange))
  })

  const toggleTheme = () => {
    const next: ThemeChoice = theme() === "dark" ? "light" : "dark"
    setThemeSignal(next)
    applyDomTheme(next)
    try {
      localStorage.setItem(THEME_STORAGE_KEY, next)
    } catch {
      // ignore
    }
  }

  return { theme, toggleTheme }
}
