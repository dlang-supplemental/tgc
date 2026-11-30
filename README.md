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

## Shared regions

Private heaps never pause each other, but a block is only kept alive by the thread that allocated it. To share GC data between threads, put it in a **region**: a heap shared by an explicit set of member threads. Collecting a region pauses only its members (for well under a millisecond in the tests); non-member threads, and every private heap, keep running. This is Phase 2 of the design (partitioned shared regions, many-to-many).

```d
import tgc;   // tgc.gcobj + tgc.region

auto frames = Region.create();
frames.attach();                       // on every thread that touches the data
auto buf = frames.make!(ubyte[])(4096);
{
    auto s = frames.enter();           // every `new` on this thread goes to the region
    queue ~= new Frame(buf);
}
frames.collect();                      // pauses members only
```

| API | What it does |
| --- | --- |
| `Region.create()` | New region (invalid, id 0, when tgc is not active) |
| `attach()` / `detach()` / `isAttached()` | Join or leave on the calling thread; members' stacks, registers, TLS and private heaps are the region's roots |
| `enter()` | Scope that routes the calling thread's allocations into the region (joins if needed; nests) |
| `useAsDefault()` | Join and route all of the thread's allocations into the region for the rest of its life |
| `make!T(args)`, `dup`, `idup`, `malloc` | Allocate directly in the region |
| `collect()` | Collect the region; parks only member threads |
| `owns(p)`, `regionOf(p)`, `stats()` | Ownership and counters (used/mapped bytes, members, collections, last/max member pause) |

Collections triggered by allocation pressure in a region also park only its members. A thread that exits leaves its regions; region blocks it created stay alive while another member references them.

**`std.concurrency`:** a message is allocated by the sender and read by the receiver, and Phobos recycles message nodes through one process-wide free list. So every thread that sends or receives must allocate in the same region, `messagingRegion()`:

```d
import std.concurrency, tgc.concurrency;

auto tid = spawnMessaging(&worker);   // worker joins messagingRegion() for life
auto s = enterMessaging();            // owner's allocations (its messages) go there too
tid.send(42);
auto reply = receiveOnly!string();
GC.collect();                         // safe on either side, also after the worker exits
```

`spawnInRegion(region, fn, args)` does the same for any region. Plain `spawn` + `send` without these helpers is not safe under tgc: it would need a druntime/Phobos hook that allocates mailbox nodes and payloads in a region shared by sender and receiver.

## Test and responsiveness check

```powershell
dub test
```

Runs smoke, correctness, region (`test/tgc_regions.d`) and responsiveness (`test/tgc_responsiveness.d`) unittests with `Tgc_default`.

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

Each version keeps its own CI snapshot at `https://dlang-supplemental.github.io/tgc/v<version>/`, the site root lists every version and its compared GCs, and `/compare/` compares GCs, versions, compilers, and operating systems side by side. Frozen reports for earlier versions live in `benchmarks/history/`.

## Requirements

* DMD 2.112+ (tested with DMD 2.114.0) or LDC (tested with LDC 1.42.0) with pluggable GC + `registerGCFactory` thread init hook (same era as SymGC integration).
* A private block belongs to the thread that allocated it, and only that thread's roots keep it alive. To hand data to another thread, allocate it in a region both threads joined (see [Shared regions](#shared-regions)), or pin it with `GC.addRoot`.
* Region blocks do not keep private blocks alive, and blocks of one region do not keep another region's blocks alive. Build shared data inside `enter()` (or with `make` / `dup`). A thread that is not a member must not hold region pointers.
* `std.concurrency` is safe only through `tgc.concurrency` (`spawnMessaging`, `enterMessaging`, `messagingRegion`); see [Shared regions](#shared-regions).
* A region collection scans its members' whole private heaps conservatively, so its pause grows with members' private heap size. Regions are never destroyed (empty pools are released by `GC.minimize`).
* Selective suspension uses druntime internals (`core.thread.osthread` suspend/resume, `suspendCount` on Posix, the thread list lock and list heads). A druntime with a public per-thread suspend API would remove that dependency.
* `GC.free` of another thread's private block is deferred to the owner's next collection. When a thread exits, its heap is handed to the main thread's heap, which finalizes and reclaims what is unreachable.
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
