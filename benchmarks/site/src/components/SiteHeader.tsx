import type { JSX } from "solid-js"
import { For, Show } from "solid-js"

import { ThemeToggle } from "~/components/ThemeToggle"
import {
  Breadcrumb,
  BreadcrumbItem,
  BreadcrumbLink,
  BreadcrumbList,
  BreadcrumbSeparator
} from "~/components/ui/breadcrumb"

export interface Crumb {
  label: string
  href?: string
}

export function SiteHeader(props: {
  crumbs: Crumb[]
  title: string
  subtitle?: JSX.Element
  meta?: JSX.Element
}) {
  return (
    <header>
      <div class="tgc-topbar border-b border-[var(--topbar-border)]">
        <div class="mx-auto flex min-h-12 max-w-[1100px] items-center justify-between gap-4 px-5 py-1.5">
          <Breadcrumb aria-label="Breadcrumb" class="min-w-0">
            <BreadcrumbList>
              <For each={props.crumbs}>
                {(crumb, idx) => {
                  const isLast = () => idx() === props.crumbs.length - 1
                  return (
                    <>
                      <BreadcrumbItem>
                        <Show
                          when={!isLast() && crumb.href}
                          fallback={
                            <BreadcrumbLink current={true} class="text-[var(--topbar-fg)]">
                              {crumb.label}
                            </BreadcrumbLink>
                          }
                        >
                          <BreadcrumbLink
                            href={crumb.href}
                            class="text-[var(--topbar-link)] underline underline-offset-2 hover:text-[var(--topbar-link-hover)]"
                          >
                            {crumb.label}
                          </BreadcrumbLink>
                        </Show>
                      </BreadcrumbItem>
                      <Show when={!isLast()}>
                        <BreadcrumbSeparator class="text-[var(--topbar-muted)]" />
                      </Show>
                    </>
                  )
                }}
              </For>
            </BreadcrumbList>
          </Breadcrumb>
          <ThemeToggle />
        </div>
      </div>

      <div class="tgc-header py-7">
        <div class="mx-auto max-w-[1100px] px-5">
          <h1 class="m-0 text-[1.9rem] font-bold tracking-tight">{props.title}</h1>
          <Show when={props.subtitle}>
            <p class="tgc-header-muted mt-1.5 text-[0.98rem]">{props.subtitle}</p>
          </Show>
          <Show when={props.meta}>
            <div class="tgc-header-muted mt-3 flex flex-wrap gap-x-5 gap-y-1.5 text-[0.9rem]">
              {props.meta}
            </div>
          </Show>
        </div>
      </div>
    </header>
  )
}
