/**
 * Standalone responsiveness demo (same logic as test/tgc_responsiveness.d).
 *
 * Build & run:
 *   dub run --config=responsiveness-demo
 * Or with runtime flag instead of Tgc_default:
 *   dub run --config=responsiveness-demo-rtflag -- --DRT-gcopt=gc:tgc
 *
 * Exits 0 on PASS and 1 on FAIL, so CI fails when the check fails.
 */
module responsiveness.main;

import tgc.gcobj;
import core.atomic;
import core.thread;
import core.time;
import core.memory;
import std.stdio;

shared bool workerStop;
shared size_t workerCollections;
shared size_t mainTicks;

/// The worker keeps going (up to `maxExtraStress`) until the main thread
/// has sampled enough ticks, so a fast collector cannot finish before there
/// is anything to measure. The cap keeps a stop-the-world GC, which can
/// starve the main thread, from hanging the run.
enum minTicks = 5;
enum maxExtraStress = 10.seconds;

enum stressRounds = 250;
enum allocsPerRound = 60;
enum blockInts = 512;

void workerStress()
{
    int[][] keep;
    const deadline = MonoTime.currTime + maxExtraStress;
    for (size_t round_ = 0;
        round_ < stressRounds
            || (atomicLoad(mainTicks) < minTicks && MonoTime.currTime < deadline);
        round_++)
    {
        foreach (_; 0 .. allocsPerRound)
            keep ~= new int[blockInts];
        GC.collect();
        atomicOp!"+="(workerCollections, 1);
        if (keep.length > 20)
            keep = keep[$ - 10 .. $];
    }
    atomicStore(workerStop, true);
}

int main()
{
    enum tickSleepMsecs = 1;
    enum maxTickStall = 250.msecs;
    enum minWorkerCollections = stressRounds / 2;

    writeln("tgc responsiveness demo (import tgc.gcobj; select gc:tgc at link or runtime)");
    auto wt = new Thread(&workerStress);
    wt.start();

    Duration worst = Duration.zero;
    size_t ticks;

    while (!atomicLoad(workerStop))
    {
        MonoTime t0 = MonoTime.currTime();
        auto scratch = new int[16];
        scratch[0] = cast(int) ticks;
        Thread.sleep(tickSleepMsecs.msecs);
        auto stall = MonoTime.currTime() - t0;
        if (stall > worst)
            worst = stall;
        ticks++;
        atomicStore(mainTicks, ticks);
    }

    wt.join();

    const cols = atomicLoad(workerCollections);
    writefln("ticks=%d workerCollections=%d worstTick=%s", ticks, cols, worst);

    if (cols < minWorkerCollections)
    {
        writeln("FAIL: worker stress too weak");
        return 1;
    }
    if (ticks < minTicks)
    {
        writeln("FAIL: main thread did not tick enough");
        return 1;
    }
    if (worst >= maxTickStall)
    {
        writefln("FAIL: worst tick %s >= threshold %s (not responsive; is gc:tgc active?)",
            worst, maxTickStall);
        return 1;
    }

    writefln("PASS: main-thread max tick stall %s < %s", worst, maxTickStall);
    return 0;
}
