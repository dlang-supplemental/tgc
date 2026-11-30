import type { Component, ComponentProps } from "solid-js"
import { splitProps } from "solid-js"

import { cn } from "~/lib/utils"

const Table: Component<ComponentProps<"table">> = (props) => {
  const [local, others] = splitProps(props, ["class"])
  return (
    <div class="relative my-3 w-full overflow-x-auto rounded-lg border border-border bg-card">
      <table class={cn("w-full border-collapse text-sm tabular-nums", local.class)} {...others} />
    </div>
  )
}

const TableHeader: Component<ComponentProps<"thead">> = (props) => {
  const [local, others] = splitProps(props, ["class"])
  return <thead class={cn("bg-muted [&_tr]:border-b", local.class)} {...others} />
}

const TableBody: Component<ComponentProps<"tbody">> = (props) => {
  const [local, others] = splitProps(props, ["class"])
  return <tbody class={cn("[&_tr:last-child]:border-0", local.class)} {...others} />
}

const TableRow: Component<ComponentProps<"tr">> = (props) => {
  const [local, others] = splitProps(props, ["class"])
  return (
    <tr
      class={cn("border-b border-border transition-colors hover:bg-muted/40", local.class)}
      {...others}
    />
  )
}

const TableHead: Component<ComponentProps<"th">> = (props) => {
  const [local, others] = splitProps(props, ["class"])
  return (
    <th
      class={cn(
        "px-2.5 py-2 text-right align-middle text-[0.86rem] font-semibold text-foreground",
        local.class
      )}
      {...others}
    />
  )
}

const TableCell: Component<ComponentProps<"td">> = (props) => {
  const [local, others] = splitProps(props, ["class"])
  return (
    <td
      class={cn("px-2.5 py-2 text-right align-middle text-[0.86rem] text-foreground", local.class)}
      {...others}
    />
  )
}

export { Table, TableHeader, TableBody, TableRow, TableHead, TableCell }
