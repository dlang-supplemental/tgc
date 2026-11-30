import path from "path"
import { defineConfig } from "vite"
import solid from "vite-plugin-solid"

export default defineConfig(({ isSsrBuild }) => ({
  base: "./",
  plugins: [solid({ ssr: true })],
  resolve: {
    alias: {
      "~": path.resolve(import.meta.dirname, "./src")
    }
  },
  ...(isSsrBuild
    ? {
        ssr: {
          noExternal: ["@kobalte/core", "lucide-solid"]
        }
      }
    : {})
}))
