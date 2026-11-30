/**
 * Focused tgc micro-benchmarks (allocator / collector internals).
 *
 * Complements `bench.d` (end-to-end stall + throughput) with workloads that
 * isolate the costs the v0.1.2 audit flagged:
 *
 *   alloc_32 / alloc_64   100k single-thread GC.malloc of 32 / 64 bytes
 *   collect_N             GC.collect() pause with N live 32-byte blocks
 *   sizeof_20k            GC.sizeOf() lookups against 20k live blocks
 *   append_20k            20k `int` appends via `~=` (time, final capacity,
 *                         number of times the array moved)
 *   responsiveness        worst main-thread 1 ms tick while a worker
 *                         allocates and collects
 *
 * Build:  dub build --config=microbench --build=release
 * Run:    ./tgc-microbench --DRT-gcopt=gc:tgc --gc-name=tgc --json tgc.json
 *         ./tgc-microbench --DRT-gcopt=gc:conservative --gc-name=conservative
 *
 * Each workload runs `--passes` times (default 5) after one warmup; the
 * median is reported.
 */
module benchmarks.micro;

import tgc.gcobj;

import core.atomic;
import core.memory;
import core.thread;
import core.time;

import std.algorithm : sort;
import std.array : appender;
import std.conv : to;
import std.file : write;
import std.format : format;
import std.stdio : stderr, writefln, writeln;
import std.string : startsWith;

__gshared int passes = 5;

double ms(Duration d) { return d.total!"nsecs" / 1_000_000.0; }

double median(double[] xs)
{
    auto s = xs.dup;
    sort(s);
    return s.length ? s[$ / 2] : 0;
}

struct Result
{
    string name;
    string unit;
    double value;      // median
    double min;
    double max;
    string extra;
}

// __gshared: tgc v0.1.2 did not scan module-level TLS, so a TLS array here
// was collected mid-run. Keep the harness valid on every version.
__gshared Result[] results;

void record(string name, string unit, double[] xs, string extra = "")
{
    auto s = xs.dup;
    sort(s);
    results ~= Result(name, unit, median(xs), s[0], s[$ - 1], extra);
}

// Keep pointers reachable through a GC-scanned array so both collectors see
// the same live set.
void*[] liveSet(size_t n, size_t sz)
{
    auto keep = new void*[n];
    foreach (i; 0 .. n)
        keep[i] = GC.malloc(sz);
    return keep;
}

double allocPass(size_t sz, size_t n)
{
    GC.collect();
    const t0 = MonoTime.currTime();
    void* last;
    foreach (i; 0 .. n)
    {
        auto p = cast(ubyte*) GC.malloc(sz);
        p[0] = cast(ubyte) i;
        last = p;
    }
    const d = MonoTime.currTime() - t0;
    if (last is null) assert(0);
    return ms(d);
}

void benchAlloc(size_t sz)
{
    enum n = 100_000;
    allocPass(sz, n);
    double[] xs;
    foreach (_; 0 .. passes)
        xs ~= allocPass(sz, n);
    // ns per allocation
    double[] ns;
    foreach (x; xs)
        ns ~= x * 1_000_000.0 / n;
    record(format("alloc_%d", sz), "ns/alloc", ns, format("%d allocs", n));
}

void benchCollect(size_t live)
{
    auto keep = liveSet(live, 32);
    GC.collect();
    double[] xs;
    foreach (_; 0 .. passes)
    {
        const t0 = MonoTime.currTime();
        GC.collect();
        xs ~= ms(MonoTime.currTime() - t0);
    }
    // keep alive
    foreach (p; keep)
        if (p is null) assert(0);
    record(format("collect_%d", live), "ms", xs, format("%d live 32B blocks", live));
    keep = null;
    GC.collect();
}

void benchSizeOf()
{
    enum live = 20_000;
    enum lookups = 20_000;
    auto keep = liveSet(live, 32);
    double[] xs;
    size_t total;
    foreach (_; 0 .. passes)
    {
        const t0 = MonoTime.currTime();
        foreach (i; 0 .. lookups)
            total += GC.sizeOf(keep[(i * 7919) % live]);
        xs ~= ms(MonoTime.currTime() - t0) * 1_000_000.0 / lookups;
    }
    if (total == 0) stderr.writeln("warning: sizeOf returned 0");
    record("sizeof_20k", "ns/lookup", xs, format("%d lookups, %d live", lookups, live));
    keep = null;
    GC.collect();
}

void benchAppend()
{
    enum n = 20_000;
    double[] xs;
    size_t cap, moves;
    foreach (_; 0 .. passes)
    {
        int[] a;
        moves = 0;
        const t0 = MonoTime.currTime();
        foreach (i; 0 .. n)
        {
            auto before = a.ptr;
            a ~= cast(int) i;
            if (a.ptr !is before)
                moves++;
        }
        xs ~= ms(MonoTime.currTime() - t0);
        cap = a.capacity;
        if (a[$ - 1] != n - 1) assert(0);
    }
    record("append_20k", "ms", xs, format("capacity=%d moves=%d", cap, moves));
}

double responsivenessPass()
{
    shared bool stop = false;
    auto wt = new Thread({
        void*[] keep;
        foreach (round; 0 .. 100)
        {
            foreach (_; 0 .. 200)
                keep ~= GC.malloc(64);
            foreach (_; 0 .. 20)
                keep ~= GC.malloc(4096);
            GC.collect();
            if (keep.length > 2000)
                keep = keep[$ - 500 .. $];
        }
        atomicStore(stop, true);
    });
    wt.start();
    Duration worst;
    while (!atomicLoad(stop))
    {
        const t0 = MonoTime.currTime();
        auto scratch = new int[16];
        scratch[0] = 1;
        const target = t0 + 1.msecs;
        while (MonoTime.currTime() < target) {}
        const d = MonoTime.currTime() - t0;
        if (d > worst) worst = d;
    }
    wt.join();
    return ms(worst);
}

void benchResponsiveness()
{
    double[] xs;
    foreach (_; 0 .. passes)
        xs ~= responsivenessPass();
    record("responsiveness", "ms worst tick", xs, "worker: 100 rounds alloc+collect");
}

string detect()
{
    string os = "unknown", arch = "unknown", comp = "unknown";
    version (Windows) os = "windows";
    version (linux) os = "linux";
    version (OSX) os = "macos";
    version (FreeBSD) os = "freebsd";
    version (X86_64) arch = "x64";
    else version (X86) arch = "x86";
    version (AArch64) arch = "arm64";
    version (LDC) comp = "ldc";
    version (DigitalMars) comp = "dmd";
    version (GNU) comp = "gdc";
    import std.compiler : version_major, version_minor;
    return format("os=%s arch=%s compiler=%s frontend=%d.%03d", os, arch, comp, version_major, version_minor);
}

int main(string[] args)
{
    string gcName = "unknown";
    string jsonPath;
    string only;
    foreach (a; args[1 .. $])
    {
        if (a.startsWith("--gc-name=")) gcName = a["--gc-name=".length .. $];
        else if (a.startsWith("--json=")) jsonPath = a["--json=".length .. $];
        else if (a.startsWith("--passes=")) passes = a["--passes=".length .. $].to!int;
        else if (a.startsWith("--only=")) only = a["--only=".length .. $];
        else { stderr.writeln("unknown arg ", a); return 2; }
    }
    bool want(string k) { return only.length == 0 || only == k; }

    if (want("alloc")) { benchAlloc(32); benchAlloc(64); }
    if (want("collect")) { benchCollect(1_000); benchCollect(5_000); benchCollect(20_000); }
    if (want("sizeof")) benchSizeOf();
    if (want("append")) benchAppend();
    if (want("resp")) benchResponsiveness();

    const meta = detect();
    writefln("tgc-microbench gc=%s %s passes=%d", gcName, meta, passes);
    foreach (r; results)
        writefln("  %-16s median=%12.3f %-14s min=%.3f max=%.3f  %s",
            r.name, r.value, r.unit, r.min, r.max, r.extra);

    if (jsonPath.length)
    {
        auto b = appender!string;
        b ~= format(`{"gc":"%s","meta":"%s","passes":%d,"results":[`, gcName, meta, passes);
        foreach (i, r; results)
            b ~= format(`%s{"name":"%s","unit":"%s","median":%.4f,"min":%.4f,"max":%.4f,"extra":"%s"}`,
                i ? "," : "", r.name, r.unit, r.value, r.min, r.max, r.extra);
        b ~= "]}\n";
        write(jsonPath, b.data);
    }
    return 0;
}
