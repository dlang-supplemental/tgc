/**
 * Multi-pass tgc vs conservative GC benchmark harness.
 *
 * Build:  dub build --config=benchmark --build=release
 * Run:    ./tgc-benchmark --DRT-gcopt=gc:tgc --passes=5 --json tgc.json
 *         ./tgc-benchmark --DRT-gcopt=gc:conservative --passes=5 --json conservative.json
 *
 * The same binary is used for both collectors; the D runtime flag selects the
 * GC. Do not compile this config with Tgc_default.
 *
 * Workloads are sized so 5 measured passes x 2 GCs finish well under a minute
 * on GitHub-hosted native runners.
 */
module benchmarks.bench;

import tgc.gcobj;

import core.atomic;
import core.memory;
import core.thread;
import core.time;

import std.algorithm : map, sort;
import std.array : appender, array, join;
import std.compiler;
import std.conv : to;
import std.datetime : Clock, UTC;
import std.file : write;
import std.math : ceil, floor, isFinite;
import std.stdio : stderr, stdout, writefln, writeln;
import std.string : format, indexOf, startsWith;

struct Options
{
    int passes = 5;
    int warmup = 1;
    string jsonPath; // empty = no file; "-" = stdout
    string gcName = "unknown";
    string osName;
    string archName;
    string compilerName;
    string compilerVersion;
    string commit;
    string jobName;
    bool emulated = false;
    int threads = 4;
    int stallMb = 0; // 0 = default (256 MiB on 64-bit, 64 MiB on 32-bit)
}

struct Stats
{
    double[] samples;
    double min = 0;
    double max = 0;
    double median = 0;
    double p95 = 0;
}

struct StallPass
{
    double stallMs;
    long ticks;
    long workerCollections;
}

struct ThroughputPass
{
    double wallMs;
    long allocs;
    double allocsPerSec;
}

int main(string[] args)
{
    Options opt;
    if (!parseArgs(args, opt))
        return 2;

    if (opt.osName.length == 0)
        opt.osName = detectOS();
    if (opt.archName.length == 0)
        opt.archName = detectArch();
    if (opt.compilerName.length == 0)
        opt.compilerName = detectCompiler();
    if (opt.compilerVersion.length == 0)
        opt.compilerVersion = detectCompilerVersion();

    const stallBytes = opt.stallMb > 0
        ? cast(size_t) opt.stallMb * 1024 * 1024
        : defaultStallBytes();

    // Warmup, then measured passes for each workload.
    foreach (_; 0 .. opt.warmup)
    {
        runStall(stallBytes);
        runSingleThread();
        runParallel(opt.threads);
    }

    StallPass[] stalls;
    ThroughputPass[] singles;
    ThroughputPass[] parallels;
    stalls.reserve(opt.passes);
    singles.reserve(opt.passes);
    parallels.reserve(opt.passes);

    foreach (i; 0 .. opt.passes)
    {
        stalls ~= runStall(stallBytes);
        singles ~= runSingleThread();
        parallels ~= runParallel(opt.threads);
        stderr.writefln("pass %d/%d  stall=%.2f ms  single=%.0f allocs/s (%.1f ms)  parallel=%.0f allocs/s (%.1f ms)",
            i + 1, opt.passes,
            stalls[$ - 1].stallMs,
            singles[$ - 1].allocsPerSec, singles[$ - 1].wallMs,
            parallels[$ - 1].allocsPerSec, parallels[$ - 1].wallMs);
    }

    auto json = renderJson(opt, stalls, singles, parallels);
    if (opt.jsonPath == "-")
        stdout.writeln(json);
    else if (opt.jsonPath.length)
    {
        write(opt.jsonPath, json ~ "\n");
        stderr.writefln("wrote %s", opt.jsonPath);
    }
    printHumanSummary(opt, stalls, singles, parallels);
    return 0;
}

void printHumanSummary(const ref Options opt, StallPass[] stalls, ThroughputPass[] singles, ThroughputPass[] parallels)
{
    auto stallStats = summarize(stalls.map!(p => p.stallMs).array);
    auto singleMs = summarize(singles.map!(p => p.wallMs).array);
    auto singleRate = summarize(singles.map!(p => p.allocsPerSec).array);
    auto parMs = summarize(parallels.map!(p => p.wallMs).array);
    auto parRate = summarize(parallels.map!(p => p.allocsPerSec).array);

    writefln("tgc-benchmark  gc=%s  os=%s  arch=%s  compiler=%s (%s)  passes=%d",
        opt.gcName, opt.osName, opt.archName, opt.compilerName, opt.compilerVersion, opt.passes);
    writefln("  responsiveness_stall     median=%.2f ms  min=%.2f  max=%.2f  p95=%.2f  (last ticks=%d collects=%d)",
        stallStats.median, stallStats.min, stallStats.max, stallStats.p95,
        stalls.length ? stalls[$ - 1].ticks : 0,
        stalls.length ? stalls[$ - 1].workerCollections : 0);
    writefln("  single_thread_throughput median=%.0f allocs/s  (median wall %.1f ms)",
        singleRate.median, singleMs.median);
    writefln("  parallel_alloc           median=%.0f allocs/s  (median wall %.1f ms, %d threads)",
        parRate.median, parMs.median, opt.threads);
}

// ---------------------------------------------------------------------------
// Workloads
// ---------------------------------------------------------------------------

// Fill a large pointer array (not a pointer-free int[]) so the collector
// must scan every slot. Typed int arrays can be skipped as no-pointers,
// which made earlier stall attempts look identical on both GCs.
enum stallRounds = 4;

size_t defaultStallBytes()
{
    if ((void*).sizeof >= 8)
        return size_t(256) * 1024 * 1024;
    return size_t(64) * 1024 * 1024;
}

StallPass runStall(size_t stallPtrBytes)
{
    if (stallPtrBytes == 0)
        stallPtrBytes = defaultStallBytes();
    shared bool workerStop = false;
    shared size_t workerCollections = 0;

    auto wt = new Thread({
        auto sink = new int(42);
        const nPtrs = stallPtrBytes / (void*).sizeof;
        auto live = new void*[](nPtrs);
        foreach (i; 0 .. live.length)
            live[i] = sink;

        foreach (round_; 0 .. stallRounds)
        {
            GC.collect();
            atomicOp!"+="(workerCollections, 1);
        }
        // Keep the live set reachable until the pass is done.
        if (live.length)
            *cast(int*) live[0] = *cast(int*) live[$ - 1];
        atomicStore(workerStop, true);
    });
    wt.start();

    // Busy-wait a 1 ms tick instead of Thread.sleep. Sleep on Windows often
    // waits the 15.6 ms timer quantum, which hides real GC stalls.
    Duration worst = Duration.zero;
    size_t ticks;
    while (!atomicLoad(workerStop))
    {
        const t0 = MonoTime.currTime();
        const target = t0 + 1.msecs;
        while (MonoTime.currTime() < target)
        {
        }
        const stall = MonoTime.currTime() - t0;
        if (stall > worst)
            worst = stall;
        ticks++;
    }
    wt.join();

    StallPass r;
    r.stallMs = nsecsToMs(worst);
    r.ticks = ticks;
    r.workerCollections = atomicLoad(workerCollections);
    return r;
}

enum smallAllocs = 400_000;
enum mediumAllocs = 40_000;
enum mediumInts = 512; // 2 KiB
enum retainMedium = 48;

ThroughputPass runSingleThread()
{
    const t0 = MonoTime.currTime();
    long n;
    int[][] keep;
    keep.reserve(retainMedium);

    foreach (i; 0 .. smallAllocs)
    {
        auto p = new int(cast(int) i);
        *p = *p + 1;
        n++;
        if ((i & 0x3FFF) == 0)
            GC.collect();
    }
    foreach (i; 0 .. mediumAllocs)
    {
        auto a = new int[mediumInts];
        a[0] = cast(int) i;
        if (keep.length < retainMedium)
            keep ~= a;
        n++;
        if ((i & 0x3FF) == 0)
            GC.collect();
    }
    GC.collect();
    if (keep.length)
        keep[0][0] = keep[0][0];

    ThroughputPass r;
    r.wallMs = nsecsToMs(MonoTime.currTime() - t0);
    r.allocs = n;
    r.allocsPerSec = rate(n, r.wallMs);
    return r;
}

enum parallelSmall = 200_000;
enum parallelMedium = 20_000;

ThroughputPass runParallel(int threadCount)
{
    if (threadCount < 1)
        threadCount = 1;

    shared long totalAllocs = 0;
    const t0 = MonoTime.currTime();

    auto threads = new Thread[threadCount];
    foreach (t; 0 .. threadCount)
    {
        threads[t] = new Thread({
            long n;
            int[][] keep;
            keep.reserve(retainMedium);
            foreach (i; 0 .. parallelSmall)
            {
                auto p = new int(cast(int) i);
                *p = *p + 1;
                n++;
                if ((i & 0x3FFF) == 0)
                    GC.collect();
            }
            foreach (i; 0 .. parallelMedium)
            {
                auto a = new int[mediumInts];
                a[0] = cast(int) i;
                if (keep.length < retainMedium)
                    keep ~= a;
                n++;
                if ((i & 0x3FF) == 0)
                    GC.collect();
            }
            GC.collect();
            if (keep.length)
                keep[0][0] = keep[0][0];
            atomicOp!"+="(totalAllocs, n);
        });
        threads[t].start();
    }
    foreach (th; threads)
        th.join();

    ThroughputPass r;
    r.wallMs = nsecsToMs(MonoTime.currTime() - t0);
    r.allocs = atomicLoad(totalAllocs);
    r.allocsPerSec = rate(r.allocs, r.wallMs);
    return r;
}

// ---------------------------------------------------------------------------
// Stats + JSON
// ---------------------------------------------------------------------------

double nsecsToMs(Duration d)
{
    return d.total!"nsecs" / 1_000_000.0;
}

double rate(long allocs, double wallMs)
{
    if (!(wallMs > 0) || !isFinite(wallMs))
        return 0;
    return allocs * 1000.0 / wallMs;
}

double percentile(double[] sorted, double p)
{
    if (sorted.length == 0)
        return 0;
    if (sorted.length == 1)
        return sorted[0];
    const idx = p * (sorted.length - 1);
    const lo = cast(size_t) floor(idx);
    auto hi = cast(size_t) ceil(idx);
    if (hi >= sorted.length)
        hi = sorted.length - 1;
    const w = idx - lo;
    return sorted[lo] * (1 - w) + sorted[hi] * w;
}

Stats summarize(double[] xs)
{
    Stats s;
    s.samples = xs.dup;
    if (xs.length == 0)
        return s;
    auto sorted = xs.dup;
    sorted.sort();
    s.min = sorted[0];
    s.max = sorted[$ - 1];
    s.median = percentile(sorted, 0.50);
    s.p95 = percentile(sorted, 0.95);
    return s;
}

string renderJson(const ref Options opt, StallPass[] stalls, ThroughputPass[] singles, ThroughputPass[] parallels)
{
    auto stallMs = summarize(stalls.map!(p => p.stallMs).array);
    auto singleMs = summarize(singles.map!(p => p.wallMs).array);
    auto singleRate = summarize(singles.map!(p => p.allocsPerSec).array);
    auto parMs = summarize(parallels.map!(p => p.wallMs).array);
    auto parRate = summarize(parallels.map!(p => p.allocsPerSec).array);
    const generated = Clock.currTime(UTC()).toISOExtString();

    auto buf = appender!string();
    buf.put("{\n");
    buf.put(`  "schema_version": 1,` ~ "\n");
    kv(buf, "gc", opt.gcName, true);
    kv(buf, "os", opt.osName, true);
    kv(buf, "arch", opt.archName, true);
    kv(buf, "compiler", opt.compilerName, true);
    kv(buf, "compiler_version", opt.compilerVersion, true);
    kv(buf, "commit", opt.commit, true);
    kv(buf, "job", opt.jobName, true);
    kv(buf, "generated_at", generated, true);
    buf.put(`  "passes": ` ~ opt.passes.to!string ~ ",\n");
    buf.put(`  "warmup": ` ~ opt.warmup.to!string ~ ",\n");
    buf.put(`  "emulated": ` ~ (opt.emulated ? "true" : "false") ~ ",\n");
    buf.put(`  "threads": ` ~ opt.threads.to!string ~ ",\n");
    buf.put(`  "stall_mb": ` ~ (opt.stallMb > 0 ? opt.stallMb.to!string : (defaultStallBytes() / (1024 * 1024)).to!string) ~ ",\n");
    buf.put(`  "benchmarks": [` ~ "\n");

    // 1. stall
    buf.put("    {\n");
    kv(buf, "name", "responsiveness_stall", true, 6);
    kv(buf, "title", "Worst main-thread stall while a worker thread allocates and collects", true, 6);
    kv(buf, "unit", "ms", true, 6);
    buf.put(`      "higher_is_better": false,` ~ "\n");
    writeStats(buf, stallMs, 6);
    buf.put(`      "passes": [` ~ "\n");
    foreach (i, p; stalls)
    {
        buf.put("        {\n");
        buf.put(`          "stall_ms": ` ~ num(p.stallMs) ~ ",\n");
        buf.put(`          "ticks": ` ~ p.ticks.to!string ~ ",\n");
        buf.put(`          "worker_collections": ` ~ p.workerCollections.to!string ~ "\n");
        buf.put(i + 1 == stalls.length ? "        }\n" : "        },\n");
    }
    buf.put("      ]\n");
    buf.put("    },\n");

    // 2. single-thread
    buf.put("    {\n");
    kv(buf, "name", "single_thread_throughput", true, 6);
    kv(buf, "title", "Single-threaded allocation and collection throughput", true, 6);
    kv(buf, "unit", "allocs_per_sec", true, 6);
    buf.put(`      "higher_is_better": true,` ~ "\n");
    kv(buf, "secondary_unit", "ms", true, 6);
    writeStats(buf, singleRate, 6, "summary");
    writeStats(buf, singleMs, 6, "wall_ms_summary");
    buf.put(`      "passes": [` ~ "\n");
    foreach (i, p; singles)
    {
        buf.put("        {\n");
        buf.put(`          "allocs_per_sec": ` ~ num(p.allocsPerSec) ~ ",\n");
        buf.put(`          "wall_ms": ` ~ num(p.wallMs) ~ ",\n");
        buf.put(`          "allocs": ` ~ p.allocs.to!string ~ "\n");
        buf.put(i + 1 == singles.length ? "        }\n" : "        },\n");
    }
    buf.put("      ]\n");
    buf.put("    },\n");

    // 3. parallel
    buf.put("    {\n");
    kv(buf, "name", "parallel_alloc", true, 6);
    kv(buf, "title", "Multi-threaded parallel allocation throughput (4 worker threads)", true, 6);
    kv(buf, "unit", "ms", true, 6);
    buf.put(`      "higher_is_better": false,` ~ "\n");
    kv(buf, "secondary_unit", "allocs_per_sec", true, 6);
    writeStats(buf, parMs, 6, "summary");
    writeStats(buf, parRate, 6, "allocs_per_sec_summary");
    buf.put(`      "passes": [` ~ "\n");
    foreach (i, p; parallels)
    {
        buf.put("        {\n");
        buf.put(`          "wall_ms": ` ~ num(p.wallMs) ~ ",\n");
        buf.put(`          "allocs_per_sec": ` ~ num(p.allocsPerSec) ~ ",\n");
        buf.put(`          "allocs": ` ~ p.allocs.to!string ~ "\n");
        buf.put(i + 1 == parallels.length ? "        }\n" : "        },\n");
    }
    buf.put("      ]\n");
    buf.put("    }\n");

    buf.put("  ]\n");
    buf.put("}\n");
    return buf.data;
}

void writeStats(A)(ref A buf, const ref Stats s, int indent, string key = "summary")
{
    const pad = " ".repeat(indent);
    buf.put(pad ~ `"` ~ key ~ `": {` ~ "\n");
    buf.put(pad ~ `  "median": ` ~ num(s.median) ~ ",\n");
    buf.put(pad ~ `  "min": ` ~ num(s.min) ~ ",\n");
    buf.put(pad ~ `  "max": ` ~ num(s.max) ~ ",\n");
    buf.put(pad ~ `  "p95": ` ~ num(s.p95) ~ "\n");
    buf.put(pad ~ "},\n");
}

string repeat(string s, int n)
{
    auto b = appender!string();
    foreach (_; 0 .. n)
        b.put(s);
    return b.data;
}

void kv(A)(ref A buf, string key, string val, bool comma, int indent = 2)
{
    buf.put(" ".repeat(indent) ~ `"` ~ key ~ `": ` ~ jsonStr(val));
    buf.put(comma ? ",\n" : "\n");
}

string num(double x)
{
    if (!isFinite(x))
        return "0";
    return format("%.6g", x);
}

string jsonStr(string s)
{
    auto b = appender!string();
    b.put('"');
    foreach (dchar c; s)
    {
        switch (c)
        {
        case '\\': b.put(`\\`); break;
        case '"': b.put(`\"`); break;
        case '\n': b.put(`\n`); break;
        case '\r': b.put(`\r`); break;
        case '\t': b.put(`\t`); break;
        default:
            if (c < 0x20)
                b.put(format("\\u%04x", cast(uint) c));
            else
                b.put(c);
        }
    }
    b.put('"');
    return b.data;
}

// ---------------------------------------------------------------------------
// CLI + host metadata
// ---------------------------------------------------------------------------

bool parseArgs(string[] args, ref Options opt)
{
    for (size_t i = 1; i < args.length; ++i)
    {
        auto a = args[i];
        string key, val;
        bool hasVal = false;
        if (a == "--help" || a == "-h")
        {
            printHelp();
            return false;
        }
        if (a.startsWith("--"))
        {
            auto eq = a.indexOf('=');
            if (eq >= 0)
            {
                key = a[2 .. eq];
                val = a[eq + 1 .. $];
                hasVal = true;
            }
            else
            {
                key = a[2 .. $];
                if (key == "emulated")
                {
                    opt.emulated = true;
                    continue;
                }
                if (i + 1 >= args.length)
                {
                    stderr.writefln("missing value for --%s", key);
                    return false;
                }
                val = args[++i];
                hasVal = true;
            }
        }
        else
        {
            stderr.writefln("unexpected argument: %s", a);
            return false;
        }

        if (!hasVal)
            continue;
        switch (key)
        {
        case "passes":
            opt.passes = val.to!int;
            if (opt.passes < 1)
            {
                stderr.writeln("--passes must be >= 1");
                return false;
            }
            break;
        case "warmup":
            opt.warmup = val.to!int;
            if (opt.warmup < 0)
            {
                stderr.writeln("--warmup must be >= 0");
                return false;
            }
            break;
        case "json":
            opt.jsonPath = val;
            break;
        case "gc-name", "gc":
            opt.gcName = val;
            break;
        case "os":
            opt.osName = val;
            break;
        case "arch":
            opt.archName = val;
            break;
        case "compiler":
            opt.compilerName = val;
            break;
        case "compiler-version":
            opt.compilerVersion = val;
            break;
        case "commit":
            opt.commit = val;
            break;
        case "job":
            opt.jobName = val;
            break;
        case "threads":
            opt.threads = val.to!int;
            break;
        case "emulated":
            opt.emulated = (val == "1" || val == "true" || val == "yes");
            break;
        case "stall-mb":
            opt.stallMb = val.to!int;
            if (opt.stallMb < 1)
            {
                stderr.writeln("--stall-mb must be >= 1");
                return false;
            }
            break;
        default:
            stderr.writefln("unknown option --%s", key);
            return false;
        }
    }
    return true;
}

void printHelp()
{
    stdout.write(
`tgc-benchmark - multi-pass GC comparison harness

Usage:
  tgc-benchmark --DRT-gcopt=gc:tgc --passes=5 --json out.json [options]
  tgc-benchmark --DRT-gcopt=gc:conservative --passes=5 --json out.json [options]

Options:
  --passes=N              Measured passes (default 5)
  --warmup=N              Unmeasured warmup passes (default 1)
  --json PATH             Write JSON to PATH ("-" for stdout; omitted: summary only)
  --gc-name NAME          Metadata label (tgc or conservative)
  --os NAME               Override OS label
  --arch NAME             Override arch label (x86, x64, arm64, ...)
  --compiler NAME         Override compiler label (dmd, ldc)
  --compiler-version STR  Compiler version string
  --commit SHA            Git commit of the tree being measured
  --job NAME              CI job name
  --threads=N             Worker threads for the parallel benchmark (default 4)
  --emulated              Mark this run as emulated (docker/QEMU)
  --stall-mb=N            Pointer-array heap size in MiB for the stall test
                          (default: 256 on 64-bit, 64 on 32-bit)
  -h, --help              Show this help
`);
}

string detectOS()
{
    version (Windows)
        return "windows";
    else version (linux)
        return "linux";
    else version (OSX)
        return "macos";
    else version (FreeBSD)
        return "freebsd";
    else version (OpenBSD)
        return "openbsd";
    else version (NetBSD)
        return "netbsd";
    else
        return "unknown";
}

string detectArch()
{
    version (X86_64)
        return "x64";
    else version (X86)
        return "x86";
    else version (AArch64)
        return "arm64";
    else version (ARM)
        return "arm";
    else version (RISCV64)
        return "riscv64";
    else
        return "unknown";
}

string detectCompiler()
{
    version (LDC)
        return "ldc";
    else version (DigitalMars)
        return "dmd";
    else version (GNU)
        return "gdc";
    else
        return "unknown";
}

string detectCompilerVersion()
{
    // Frontend version, e.g. 2.112. Frontend version_minor is like 112.
    return format("frontend %d.%03d", version_major, version_minor);
}
