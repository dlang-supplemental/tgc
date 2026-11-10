# tgc

Opt-in **thread-local garbage collector** for D (`tgc`). Each attached thread owns a private heap arena; collection on one thread does not stop-the-world pause sibling threads or detached `@nogc` workers.

Informal name: realtime GC. Registered runtime name: `tgc`.

**DUB:** [tgc](https://code.dlang.org/packages/tgc) · **Repo:** [dlang-supplemental/tgc](https://github.com/dlang-supplemental/tgc)

Part of [dlang-supplemental](https://github.com/dlang-supplemental). Design write-up: [Thread-local GC (tgc) for D](https://dlang-supplemental.github.io/docs/home/blog/thread-local-gc-tgc/).

## Install

```powershell
dub add tgc
```

## Enable

Import the hook module so the factory is linked, then select the collector:

```d
import tgc.gcobj;

// Option A — runtime flag (no Tgc_default version)
// ./app --DRT-gcopt=gc:tgc

// Option B — default at link time (add versions "Tgc_default" to your dub config,
// or depend on tgc and use the version in your dub.sdl)
// gcobj embeds rt_options when Tgc_default is defined:
extern(C) __gshared rt_options = ["gcopt=gc:tgc"];
```

| Approach | DUB | Run |
| --- | --- | --- |
| Link-time default | `versions "Tgc_default"` in your app or use config `unittest` / `responsiveness-demo` | `./your-app` (no extra flags) |
| Runtime flag | No `Tgc_default`; still `import tgc.gcobj;` | `./your-app --DRT-gcopt=gc:tgc` |

## Test and responsiveness check

```powershell
dub test
```

Runs smoke (`test/tgc_smoke.d`) and responsiveness (`test/tgc_responsiveness.d`) unittests with `Tgc_default`.

Runtime-flag selection (same tests, no `Tgc_default`):

```powershell
dub test --config=unittest-rtflag -- --DRT-gcopt=gc:tgc
```

Standalone demo (prints PASS/FAIL and worst main-thread tick stall):

```powershell
dub run --config=responsiveness-demo
dub run --config=responsiveness-demo-rtflag -- --DRT-gcopt=gc:tgc
```

**Responsiveness metric:** while a worker thread allocates and calls `GC.collect()` on its own heap, the main thread sleeps 1 ms per tick and records the worst tick duration. Pass when worst stall `< 250 ms` and the main thread completes at least 50 ticks (see `test/tgc_responsiveness.d`). Default stop-the-world GC typically fails this under the same load.

## Requirements

* DMD 2.112+ or LDC with pluggable GC + `registerGCFactory` thread init hook (same era as SymGC integration).
* Prefer message passing / ownership transfer across threads; unrestricted shared mutable GC pointers are unsupported in v1.
* Upstream prototype: [dlang/dmd#23514](https://github.com/dlang/dmd/pull/23514)

## Learn the code

The live implementation is dense.
Rather than start in [`gc.d`](source/core/internal/gc/impl/tgc/gc.d), follow a **reconstructed** teaching walk (not literal git history):

. [`pathogenesis/manifest.sdl`](pathogenesis/manifest.sdl) — ordered steps
. [`pathogenesis/steps/`](pathogenesis/steps/) — naive sketches + lesson notes
. [`composition/aspects.sdl`](composition/aspects.sdl) — finished-system aspect map
. Schema: [`pathogenesis/SCHEMA.adoc`](pathogenesis/SCHEMA.adoc)

Design background:
[Pathogenesis and composition](https://connectome-fs.github.io/connectome-fs/manual/connectome-fs/0.1/explanation/pathogenesis-and-composition.html)
(connectome-fs).

## Changelog

See [CHANGELOG.adoc](CHANGELOG.adoc).

## License

BSL-1.0 — see [LICENSE](LICENSE).
