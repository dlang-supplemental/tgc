import type { Component, ComponentProps } from "solid-js"
import { splitProps } from "solid-js"

import type { VariantProps } from "class-variance-authority"
import { cva } from "class-variance-authority"

import { cn } from "~/lib/utils"

const calloutVariants = cva("rounded-lg border px-4 py-3.5 text-sm leading-relaxed", {
  variants: {
    variant: {
      info: "border-border bg-info text-info-foreground",
      accent: "border-border border-l-4 border-l-primary bg-card text-card-foreground",
      caveat: "caveat-callout"
    }
  },
  defaultVariants: {
    variant: "info"
  }
})

type CalloutProps = ComponentProps<"aside"> & VariantProps<typeof calloutVariants>

const Callout: Component<CalloutProps> = (props) => {
  const [local, others] = splitProps(props, ["class", "variant"])
  return <aside class={cn(calloutVariants({ variant: local.variant }), local.class)} {...others} />
}

export { Callout, calloutVariants }
