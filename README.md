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

**Responsiveness metric:** while a worker thread allocates and calls `GC.collect()` on its own heap, the main thread sleeps 1 ms per tick and records the worst tick duration. Pass when worst stall `< 250 ms` and the main thread completes at least 5 ticks (see `test/tgc_responsiveness.d`). Default stop-the-world GC typically fails this under the same load.

## Benchmarks

Live comparison of `tgc` vs the default `conservative` GC (worst main-thread stall, single-thread allocation throughput, and multi-thread allocation throughput), measured on GitHub-hosted Windows, macOS, Linux, and FreeBSD runners:

**[tgc benchmark report](https://dlang-supplemental.github.io/tgc/)**

Each CI run on `main` publishes that HTML report to GitHub Pages and also uploads a `tgc-benchmarks-report` artifact (a zip of the same `site/` folder). The workflow is `.github/workflows/benchmarks.yml`. Linux armhf and riscv64 are tested in CI under QEMU but are left out of the timing report, because emulation would distort the numbers.

Run the suite locally (build once, then run the same binary against each GC):

```powershell
dub build --config=benchmark --build=release
./tgc-benchmark --DRT-gcopt=gc:tgc --passes=5 --json tgc.json
./tgc-benchmark --DRT-gcopt=gc:conservative --passes=5 --json conservative.json
```

Or in one step per collector: `dub run --config=benchmark --build=release -- --DRT-gcopt=gc:tgc --passes=5`.

Allocator micro-benchmarks (small-object allocation, `GC.collect()` at 1k/5k/20k live blocks, `GC.sizeOf`, `~=` appends):

```shell
dub build --config=microbench --build=release
./tgc-microbench --DRT-gcopt=gc:tgc --gc-name=tgc
./tgc-microbench --DRT-gcopt=gc:conservative --gc-name=conservative
```

Each version keeps its own CI report at `https://dlang-supplemental.github.io/tgc/v<version>/`; the site root shows the latest and `versions.html` lists them all. Frozen reports for earlier versions live in `benchmarks/history/`.

## Requirements

* DMD 2.112+ or LDC with pluggable GC + `registerGCFactory` thread init hook (same era as SymGC integration).
* A block belongs to the thread that allocated it, and only that thread's roots keep it alive. Before handing a GC pointer to another thread, pin it with `GC.addRoot` (global roots are scanned by every heap) or keep a reference on the owning thread until the receiver is done.
* `std.concurrency` message passing is not safe under tgc yet: message nodes are allocated on the sender's heap but only referenced from the receiver's mailbox.
* `GC.free` of another thread's block is deferred to the owner's next collection. When a thread exits, its heap is handed to the main thread's heap, which finalizes and reclaims what is unreachable.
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
