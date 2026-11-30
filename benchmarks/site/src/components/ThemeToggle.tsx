import { Moon, Sun } from "lucide-solid"

import { Button } from "~/components/ui/button"
import { createTheme } from "~/lib/theme"

export function ThemeToggle() {
  const { theme, toggleTheme } = createTheme()
  const isDark = () => theme() === "dark"
  const label = () => (isDark() ? "Switch to light theme" : "Switch to dark theme")

  return (
    <Button
      type="button"
      variant="ghost"
      size="icon"
      id="theme-toggle"
      aria-pressed={isDark()}
      aria-label={label()}
      title={label()}
      onClick={toggleTheme}
      class="size-9 shrink-0 rounded-md border border-white/35 bg-transparent text-[var(--topbar-fg)] hover:bg-white/15 hover:text-[var(--topbar-fg)] focus-visible:ring-[var(--topbar-link)] focus-visible:ring-offset-[var(--topbar-bg)]"
    >
      <Sun class="hidden size-[1.15rem] dark:block" aria-hidden="true" />
      <Moon class="block size-[1.15rem] dark:hidden" aria-hidden="true" />
    </Button>
  )
}
