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
      class="shrink-0 rounded-lg border border-white/40 bg-transparent text-[var(--header-fg)] hover:bg-white/15 hover:text-[var(--header-fg)] focus-visible:ring-[var(--header-link)] focus-visible:ring-offset-[var(--header-bg)]"
    >
      <Sun class="hidden size-5 dark:block" aria-hidden="true" />
      <Moon class="block size-5 dark:hidden" aria-hidden="true" />
    </Button>
  )
}
