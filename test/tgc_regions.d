/**
 * Tests for partitioned shared regions (`tgc.region`, `tgc.concurrency`).
 *
 * Run in the `unittest` (Tgc_default) and `unittest-rtflag`
 * (--DRT-gcopt=gc:tgc) configurations.
 */
module tgc_regions;

import tgc;
import tgc.concurrency : messagingRegion, enterMessaging, spawnMessaging;

import core.atomic;
import core.memory;
import core.thread;
import core.time;

private:

enum size_t hideMask = cast(size_t) 0x5A5A_5A5A_5A5A_5A5A;

pragma(inline, false) void scrubStack()
{
    ubyte[32 * 1024] buf = void;
    (cast(shared(ubyte)[]) buf[])[] = 0;
}

shared int regionDtors;

class RegionObj
{
    int[12] payload;
    ~this()
    {
        atomicOp!"+="(regionDtors, 1);
    }
}

/// Region garbage that is unreachable once this returns.
pragma(inline, false) void makeRegionGarbage(Region r, int n)
{
    auto s = r.enter();
    foreach (i; 0 .. n)
    {
        auto o = new RegionObj;
        o.payload[0] = i;
    }
}

/// Region garbage that reuses small slots with a fixed fill pattern.
pragma(inline, false) void overwriteRegion(Region r, size_t ints, int n)
{
    auto s = r.enter();
    foreach (i; 0 .. n)
    {
        auto a = new int[](ints);
        a[] = 0x0BAD_F00D;
    }
}

bool waitFor(scope bool delegate() cond, Duration timeout = 10.seconds)
{
    const deadline = MonoTime.currTime + timeout;
    while (!cond())
    {
        if (MonoTime.currTime > deadline)
            return false;
        Thread.sleep(1.msecs);
    }
    return true;
}

unittest // tgc is the active collector
{
    assert(tgcActive(), "tests must run with gc:tgc (Tgc_default or --DRT-gcopt=gc:tgc)");
}

unittest // membership: attach, detach, non-members cannot allocate
{
    auto r = Region.create();
    assert(r.valid);
    assert(!r.isAttached);
    assert(r.malloc(64) is null, "non-member allocated in a region");
    assert(r.attach());
    assert(r.attach()); // idempotent
    assert(r.isAttached);
    assert(r.stats.members == 1);
    auto p = r.malloc(64);
    assert(p !is null && r.owns(p) && regionOf(p) == r.id);
    assert(!r.owns(new int));
    assert(regionOf(new int) == 0);
    assert(r.detach());
    assert(!r.isAttached && r.stats.members == 0);
    assert(r.malloc(64) is null);
    assert(!Region.init.valid && !Region.init.attach());
}

unittest // allocation, survival across collections, reclamation when unreferenced
{
    auto r = Region.create();
    r.attach();
    auto keep = r.make!(int[])(1000);
    keep[] = 7;
    auto obj = r.make!RegionObj;
    obj.payload[] = 3;
    assert(r.owns(keep.ptr) && r.owns(cast(void*) obj));

    atomicStore(regionDtors, 0);
    makeRegionGarbage(r, 500);
    scrubStack();
    foreach (_; 0 .. 3)
    {
        r.collect();
        GC.collect(); // private collections never free region blocks
        overwriteRegion(r, 12, 200);
    }
    assert(atomicLoad(regionDtors) >= 400, "unreachable region objects were not finalized");
    foreach (x; keep)
        assert(x == 7, "live region array was freed");
    foreach (x; obj.payload)
        assert(x == 3, "live region object was freed");
    assert(r.stats.collections >= 3);
    keep = null;
    obj = null;
}

unittest // enter() routes allocations; scopes nest; appends and realloc stay in the region
{
    auto a = Region.create();
    auto b = Region.create();
    a.attach();
    b.attach();
    int[] arr;
    {
        auto sa = a.enter();
        auto x = new int;
        assert(a.owns(x));
        {
            auto sb = b.enter();
            assert(b.owns(new int));
        }
        assert(a.owns(new int), "leaving a nested scope must restore the outer region");
        foreach (i; 0 .. 20_000)
            arr ~= i;
        assert(a.owns(arr.ptr));
    }
    assert(regionOf(new int) == 0, "allocations after the scope must be private again");
    // Growing a region array in place from outside a scope keeps it there.
    arr.reserve(arr.length + 4096);
    assert(a.owns(arr.ptr));
    foreach (i, x; arr)
        assert(x == cast(int) i);

    auto p = a.malloc(100);
    auto q = GC.realloc(p, 10_000);
    assert(a.owns(q), "realloc moved a region block out of its region");
    auto q2 = GC.realloc(q, 64);
    assert(a.owns(q2));
    GC.free(q2); // members may free region blocks
}

__gshared Throwable workerFailure;

/// A region pointer held only on a member's stack survives region
/// collections (the member is parked and scanned), even after its creator
/// dropped every reference: main -> worker handoff.
unittest
{
    auto r = Region.create();
    r.attach();
    shared size_t hidden;
    shared bool ready, stop, ok;

    static void publish(Region r, ref shared size_t slot)
    {
        auto data = r.make!(int[])(48);
        foreach (i, ref x; data)
            x = cast(int)(i * 3 + 1);
        atomicStore(slot, cast(size_t) data.ptr ^ hideMask);
    }
    publish(r, hidden);
    scrubStack();

    auto t = new Thread({
        try
        {
            r.attach();
            auto data = (cast(int*)(atomicLoad(hidden) ^ hideMask))[0 .. 48];
            atomicStore(hidden, cast(size_t) 0);
            atomicStore(ready, true);
            bool good = true;
            while (!atomicLoad(stop))
            {
                foreach (i, x; data)
                    if (x != cast(int)(i * 3 + 1))
                        good = false;
            }
            atomicStore(ok, good);
        }
        catch (Throwable e)
            workerFailure = e;
    });
    t.start();
    assert(waitFor(() => atomicLoad(ready)));
    foreach (_; 0 .. 40)
    {
        overwriteRegion(r, 48, 300);
        r.collect();
    }
    atomicStore(stop, true);
    t.join();
    assert(workerFailure is null);
    assert(atomicLoad(ok), "region data held only by a parked member was freed");
    assert(r.stats.collections >= 40);
}

class Box
{
    int[] payload;
}

/// Worker -> main: a worker fills a region object owned by main and exits;
/// the data survives collections after the worker has left the region.
unittest
{
    auto r = Region.create();
    r.attach();
    auto box = r.make!Box;
    auto t = new Thread({
        r.attach();
        auto s = r.enter();
        auto d = new int[](5000);
        foreach (i, ref x; d)
            x = cast(int) i;
        box.payload = d;
    });
    t.start();
    t.join();
    assert(r.stats.members == 1, "an exited thread is still a region member");
    scrubStack();
    foreach (_; 0 .. 4)
    {
        overwriteRegion(r, 64, 400);
        GC.collect();
        r.collect();
    }
    assert(box.payload.length == 5000);
    foreach (i, x; box.payload)
        assert(x == cast(int) i, "region data written by an exited worker was freed");
}

struct Holder
{
    int[] regionData;
}

Holder* tlsHolder; // TLS -> private block -> region block

pragma(inline, false) void fillHolder(Region r)
{
    tlsHolder = new Holder; // private heap of this thread
    tlsHolder.regionData = r.make!(int[])(256);
    tlsHolder.regionData[] = 99;
}

unittest // a member's private heap keeps region blocks alive
{
    auto r = Region.create();
    r.attach();
    fillHolder(r);
    assert(regionOf(tlsHolder) == 0 && r.owns(tlsHolder.regionData.ptr));
    scrubStack();
    foreach (_; 0 .. 4)
    {
        overwriteRegion(r, 256, 200);
        r.collect();
    }
    foreach (x; tlsHolder.regionData)
        assert(x == 99, "region block referenced from a private block was freed");
    tlsHolder = null;
}

// ---- std.concurrency -----------------------------------------------------
// std.concurrency recycles message nodes process-wide, so every thread that
// sends uses the one messaging region (see tgc.concurrency).

string expected(int n)
{
    import std.conv : to;
    return "msg-" ~ n.to!string ~ "-" ~ (n * 7).to!string;
}

void echoWorker()
{
    import std.concurrency : receiveOnly, ownerTid, send;

    for (;;)
    {
        const n = receiveOnly!int();
        if (n < 0)
            break;
        ownerTid.send(expected(n));
        if (n % 8 == 0)
            GC.collect(); // private heap and the region (parks the owner)
    }
    ownerTid.send("bye");
}

unittest // std.concurrency: spawn, send, receiveOnly, GC.collect on both sides and after exit
{
    import std.concurrency : receiveOnly, send;

    auto r = messagingRegion();
    const members0 = r.stats.members;
    string[] got;
    {
        auto s = enterMessaging();
        auto tid = spawnMessaging(&echoWorker);
        foreach (i; 0 .. 600)
        {
            tid.send(i);
            got ~= receiveOnly!string();
            if (i % 16 == 0)
                GC.collect();
        }
        tid.send(-1);
        assert(receiveOnly!string() == "bye");
    }
    assert(waitFor(() => r.stats.members == members0), "worker never left the region");
    scrubStack();
    foreach (_; 0 .. 3)
    {
        overwriteRegion(r, 4, 2000);
        GC.collect();
    }
    assert(got.length == 600);
    foreach (i, m; got)
        assert(m == expected(cast(int) i), "message payload corrupted");
}

unittest // several workers message the owner concurrently through one region
{
    import std.concurrency : receiveOnly, send, ownerTid, Tid;

    static void chatter(int id)
    {
        import std.concurrency : receiveOnly, ownerTid, send;
        foreach (i; 0 .. 200)
        {
            ownerTid.send(id, expected(id * 1000 + i));
            if (i % 32 == 0)
                GC.collect();
        }
    }

    auto r = messagingRegion();
    const members0 = r.stats.members;
    int[4] seen;
    {
        auto s = enterMessaging();
        foreach (id; 0 .. 4)
            spawnMessaging(&chatter, id);
        foreach (k; 0 .. 800)
        {
            auto m = receiveOnly!(int, string)();
            assert(m[1] == expected(m[0] * 1000 + seen[m[0]]), "out-of-order or corrupted message");
            seen[m[0]]++;
            if (k % 50 == 0)
                GC.collect();
        }
    }
    assert(seen == [200, 200, 200, 200]);
    assert(waitFor(() => r.stats.members == members0));
}

// ---- isolation ------------------------------------------------------------

/// Members collecting their region never pause a thread that is not a
/// member: the main thread here keeps ticking while two workers allocate
/// into and collect a shared region.
unittest
{
    auto r = Region.create(); // main thread does not join
    shared bool stop;
    shared int started;
    shared size_t rounds;

    void work()
    {
        r.attach();
        atomicOp!"+="(started, 1);
        int[][] keep;
        while (!atomicLoad(stop))
        {
            {
                auto s = r.enter();
                foreach (i; 0 .. 2000)
                {
                    auto a = new int[](16);
                    if (keep.length < 256)
                        keep ~= a;
                }
            }
            r.collect();
            atomicOp!"+="(rounds, 1);
        }
    }

    auto w1 = new Thread(&work);
    auto w2 = new Thread(&work);
    w1.start();
    w2.start();
    assert(waitFor(() => atomicLoad(started) == 2));

    Duration worst;
    size_t ticks;
    const end = MonoTime.currTime + 1500.msecs;
    while (MonoTime.currTime < end && atomicLoad(rounds) < 200)
    {
        const t0 = MonoTime.currTime;
        while (MonoTime.currTime < t0 + 1.msecs)
        {
        }
        const d = MonoTime.currTime - t0;
        if (d > worst)
            worst = d;
        ticks++;
    }
    atomicStore(stop, true);
    w1.join();
    w2.join();
    assert(atomicLoad(rounds) >= 10, "region workers made no progress");
    assert(r.stats.collections >= 10);
    // Generous bound: the workers never park this thread, so only OS
    // scheduling noise shows up here.
    assert(worst < 100.msecs, "a region collection paused a non-member thread");
}

// ---- audit regressions (#3, #4, #5, #8, #10, #11, #14) ----------------------

__gshared Region finR2;
__gshared void* finLocalPtr;
shared int finSawInFinalizer;
shared int finTotalRan;

class RegionFinalizerChecks
{
    int[8] data;
    ~this()
    {
        if (GC.inFinalizer())
            atomicOp!"+="(finSawInFinalizer, 1);
        // Must all be safe no-ops (no deadlock with R1.lock / regionCollectLock / R2.lock)
        GC.collect();
        finR2.collect();
        GC.free(finLocalPtr);
        atomicOp!"+="(finTotalRan, 1);
    }
}

class PrivateFinalizerCallsCollect
{
    int x;
    ~this()
    {
        assert(GC.inFinalizer());
        GC.collect(); // must not collect joined regions from inside a private finalizer
    }
}

pragma(inline, false) void makeRegionFinChecks(Region r, int n)
{
    auto s = r.enter();
    foreach (i; 0 .. n)
    {
        auto o = new RegionFinalizerChecks;
        o.data[0] = i;
    }
}

pragma(inline, false) void makePrivateFinCollect(int n)
{
    foreach (i; 0 .. n)
    {
        auto o = new PrivateFinalizerCallsCollect;
        o.x = i;
    }
}

unittest // #3: region finalizer sets GC.inFinalizer(), avoids AB-BA deadlock, and private finalizer skips regions
{
    auto r1 = Region.create();
    auto r2 = Region.create();
    r1.attach();
    r2.attach();
    finR2 = r2;
    finLocalPtr = GC.malloc(64);
    atomicStore(finSawInFinalizer, 0);
    atomicStore(finTotalRan, 0);

    shared bool stop;
    auto contender = new Thread({
        r1.attach();
        r2.attach();
        while (!atomicLoad(stop))
        {
            r1.collect();
            r2.collect();
        }
    });
    contender.start();

    makeRegionFinChecks(r1, 80);
    scrubStack();
    foreach (_; 0 .. 4)
        r1.collect();

    atomicStore(stop, true);
    contender.join();

    const ran = atomicLoad(finTotalRan);
    assert(ran >= 50, "region finalizers did not run");
    assert(atomicLoad(finSawInFinalizer) == ran, "GC.inFinalizer() returned false inside region finalizer");
    assert(GC.sizeOf(finLocalPtr) >= 64, "GC.free(localPtr) inside region finalizer freed live private block");
    finLocalPtr = null;

    // Private finalizer calling GC.collect() must not trigger region collections.
    auto r3 = Region.create();
    r3.attach();
    const colsBefore = r3.stats.collections;
    makePrivateFinCollect(100);
    scrubStack();
    GC.collect(); // runs private collectHeap + 1 collectRegion(r3)
    // Only the single outer collectRegion(r3) should have run, NOT 100 from inside destructors.
    assert(r3.stats.collections == colsBefore + 1, "private finalizer triggered region collections");
}

unittest // #4: thread exit handoff to orphanList has no UAF window against concurrent collectRegion
{
    auto r = Region.create();
    r.attach();
    scope (exit) r.detach();
    static __gshared Holder*[40] handed;
    handed[] = null;
    scope (exit) handed[] = null;

    shared bool stop;
    auto collector = new Thread({
        r.attach();
        while (!atomicLoad(stop))
        {
            overwriteRegion(r, 32, 40);
            r.collect();
        }
    });
    collector.start();

    foreach (i; 0 .. handed.length)
    {
        auto w = new Thread({
            r.attach();
            auto h = new Holder; // private heap of exiting worker
            h.regionData = r.make!(int[])(32);
            h.regionData[] = 0x12340000 + cast(int) i;
            handed[i] = h;
            // Exit immediately while `collector` hammers `r.collect()`.
        });
        w.start();
        w.join();
    }

    atomicStore(stop, true);
    collector.join();

    foreach (i, h; handed)
    {
        assert(h !is null);
        foreach (x; h.regionData)
            assert(x == 0x12340000 + cast(int) i, "region block freed during worker exit window");
    }
}

unittest // #4 fairness: heavy private heap member is not starved by a tight region collector loop
{
    auto r = Region.create();
    r.attach();

    // Populate main's private heap with 32 MiB of scannable blocks so each
    // region collection pauses main for multiple milliseconds.
    enum size_t targetBytes = 32 * 1024 * 1024;
    enum size_t chunkBytes = 32 * 1024;
    enum size_t numChunks = targetBytes / chunkBytes;
    enum size_t wordsPerChunk = chunkBytes / (void*).sizeof;
    auto ballast = new void*[][](numChunks);
    foreach (i; 0 .. numChunks)
        ballast[i] = new void*[](wordsPerChunk);

    shared bool ready;
    shared bool stop;
    shared size_t collectorRounds;
    bool collectorJoined = false;
    auto collector = new Thread({
        r.attach();
        atomicStore(ready, true);
        while (!atomicLoad(stop))
        {
            overwriteRegion(r, 32, 40);
            r.collect();
            atomicOp!"+="(collectorRounds, 1);
        }
    });
    collector.start();
    scope (exit)
    {
        if (!collectorJoined)
        {
            atomicStore(stop, true);
            collector.join();
            collectorJoined = true;
        }
        r.detach();
        ballast = null;
        GC.collect();
        GC.minimize();
    }
    assert(waitFor(() => atomicLoad(ready)));

    const t0 = MonoTime.currTime;
    size_t privateCols = 0;
    size_t workersDone = 0;
    while (privateCols < 4 || workersDone < 8 || atomicLoad(collectorRounds) < 5)
    {
        if (MonoTime.currTime - t0 > 5.seconds)
            break;
        // Private allocation churn + collection (exercises Pool.clearMarks / sweep
        // on main's 32 MiB heap while collector concurrently hammers r.collect()).
        if (privateCols < 4)
        {
            auto tmp = new void*[](1024);
            tmp[0] = null;
            GC.collect();
            privateCols++;
        }

        // Short-lived attached workers exercising r.attach / r.make / exit under load.
        if (workersDone < 8)
        {
            foreach (_; 0 .. 2)
            {
                auto w = new Thread({
                    r.attach();
                    auto a = r.make!(int[])(32);
                    a[0] = 1;
                });
                w.start();
                w.join();
                workersDone++;
            }
        }
        else if (privateCols >= 4 && atomicLoad(collectorRounds) < 5)
        {
            Thread.sleep(5.msecs);
        }
    }
    const elapsed = MonoTime.currTime - t0;

    atomicStore(stop, true);
    collector.join();
    collectorJoined = true;

    assert(ballast.length == numChunks && ballast[0].length == wordsPerChunk);
    assert(privateCols >= 4 && workersDone >= 8,
        "main thread was starved by region collector");
    assert(atomicLoad(collectorRounds) >= 5 && r.stats.collections >= 5,
        "region collector made insufficient progress");
    assert(elapsed < 5.seconds,
        "region collector fairness test exceeded 5s bound");
}

unittest // #5: concurrent attach/detach/enter/leave stress on r.members
{
    auto r = Region.create();
    shared bool failed;

    Thread[] workers;
    foreach (_; 0 .. 6)
    {
        auto t = new Thread({
            foreach (k; 0 .. 150)
            {
                r.attach();
                {
                    auto s = r.enter();
                    auto a = new int[](8);
                    a[0] = k;
                }
                if (!r.detach())
                    atomicStore(failed, true);
            }
        });
        t.start();
        workers ~= t;
    }
    foreach (t; workers)
        t.join();
    assert(!atomicLoad(failed));
    assert(r.stats.members == 0);
}

unittest // #8: OutOfMemoryError inside Region.malloc does not leak r.lock
{
    import core.exception : OutOfMemoryError;

    auto r = Region.create();
    r.attach();
    bool oom = false;
    void* res = null;
    try
        res = r.malloc(size_t.max / 2);
    catch (OutOfMemoryError)
        oom = true;
    assert(oom || res is null);
    // Lock must still be acquirable and region usable.
    auto ok = r.malloc(64);
    assert(ok !is null && r.owns(ok));
    r.collect();
    assert(r.detach());
}

unittest // #10: spawnMessaging called *outside* enterMessaging() allocates MessageBox in region
{
    import std.concurrency : receiveOnly, send, ownerTid;

    static void pongWorker()
    {
        import std.concurrency : receiveOnly, ownerTid, send;
        const n = receiveOnly!int();
        ownerTid.send(n * 2);
    }

    // Notice: intentionally called OUTSIDE enterMessaging(), matching the doc comment.
    auto tid = spawnMessaging(&pongWorker);
    {
        auto s = enterMessaging();
        tid.send(21);
        assert(receiveOnly!int() == 42);
    }
}

unittest // #11 & #14: realloc private/non-member semantics, allocatedInCurrentThread, reserve in region
{
    auto r = Region.create();
    r.attach();

    // Private block realloc inside r.enter() stays private.
    auto priv = cast(ubyte*) GC.malloc(48, GC.BlkAttr.NO_SCAN);
    priv[0] = 55;
    {
        auto s = r.enter();
        auto moved = cast(ubyte*) GC.realloc(priv, 10_000);
        assert(moved !is null && moved[0] == 55);
        assert(regionOf(moved) == 0, "realloc moved a private block into the redirected region");
        GC.free(moved);
    }

    // Non-member realloc on a region block copies out safely instead of allocating into r.
    auto regBuf = cast(ubyte*) r.malloc(64, GC.BlkAttr.NO_SCAN);
    regBuf[0] = 88;
    shared bool nonMemberOk;
    auto outsider = new Thread({
        assert(!r.isAttached);
        auto copy = cast(ubyte*) GC.realloc(regBuf, 10_000);
        if (copy !is null && copy[0] == 88 && regionOf(copy) == 0)
            atomicStore(nonMemberOk, true);
        GC.free(copy);
    });
    outsider.start();
    outsider.join();
    assert(atomicLoad(nonMemberOk), "non-member realloc on region block failed or allocated into region");

    // #14: allocatedInCurrentThread counts region allocations, and reserve honors enter().
    const allocBefore = GC.allocatedInCurrentThread();
    auto p = r.malloc(4096);
    assert(p !is null);
    assert(GC.allocatedInCurrentThread() >= allocBefore + 4096,
        "allocatedInCurrentThread did not count region allocation");

    const mappedBefore = r.stats.mappedBytes;
    {
        auto s = r.enter();
        const reserved = GC.reserve(2 * 1024 * 1024);
        assert(reserved >= 2 * 1024 * 1024);
    }
    assert(r.stats.mappedBytes >= mappedBefore + 2 * 1024 * 1024,
        "GC.reserve inside region.enter() did not reserve in the region");
}

__gshared Region ctxFiberRegion;
__gshared Throwable ctxFiberFailure;
__gshared size_t ctxFiberYields;

void ctxFiberBody()
{
    try
    {
        // Region-only array held exclusively on this fiber's stack (not in a
        // closure, main stack, or global). Must survive collectRegion even when
        // the member thread is parked mid-pushContext or mid-popContext.
        auto data = ctxFiberRegion.make!(int[])(64);
        foreach (k, ref x; data)
            x = 0x24680000 + cast(int) k;
        const n = ctxFiberYields;
        foreach (_; 0 .. n)
        {
            Fiber.yield();
            foreach (k, x; data)
                if (x != 0x24680000 + cast(int) k)
                    assert(false, "region block on fiber stack freed during pushContext/popContext");
        }
    }
    catch (Throwable e)
        ctxFiberFailure = e;
}

unittest // #9: collectRegion keeps fiber-stack region roots alive across pushContext/popContext
{
    auto r = Region.create();
    r.attach();
    scope (exit) r.detach();

    ctxFiberRegion = r;
    ctxFiberFailure = null;
    ctxFiberYields = 8000;
    scope (exit)
    {
        ctxFiberRegion = Region.init;
        ctxFiberFailure = null;
    }

    shared bool ready;
    shared bool stop;
    shared size_t regionCols;
    bool collectorJoined = false;
    auto collector = new Thread({
        r.attach();
        atomicStore(ready, true);
        while (!atomicLoad(stop))
        {
            overwriteRegion(r, 64, 60);
            r.collect();
            atomicOp!"+="(regionCols, 1);
        }
    });
    collector.start();
    scope (exit)
    {
        if (!collectorJoined)
        {
            atomicStore(stop, true);
            collector.join();
            collectorJoined = true;
        }
    }
    assert(waitFor(() => atomicLoad(ready)));

    auto f = new Fiber(&ctxFiberBody);
    const deadline = MonoTime.currTime + 5.seconds;
    while (f.state != Fiber.State.TERM)
        f.call();
    while (atomicLoad(regionCols) < 10 && ctxFiberFailure is null && MonoTime.currTime < deadline)
    {
        f.reset();
        while (f.state != Fiber.State.TERM)
            f.call();
    }

    atomicStore(stop, true);
    collector.join();
    collectorJoined = true;

    assert(ctxFiberFailure is null, ctxFiberFailure ? ctxFiberFailure.msg : "");
    assert(atomicLoad(regionCols) >= 10, "region collector made insufficient progress");
}

unittest // #4/#8: rapid Thread.start under concurrent collectRegion never throws, hangs, or leaks locks
{
    auto r = Region.create();
    r.attach();
    scope (exit) r.detach();

    // Keep a region block reachable only from main's stack/registers while
    // main hammers Thread.start (ZwCreateThreadEx on Windows).
    auto mainLive = r.make!(int[])(64);
    foreach (k, ref x; mainLive)
        x = 0x5A5A0000 + cast(int) k;

    shared bool bystanderReady;
    shared bool collectorReady;
    shared bool stop;
    shared size_t regionCols;
    __gshared Throwable bystanderErr;
    __gshared Throwable collectorErr;
    bystanderErr = null;
    collectorErr = null;
    scope (exit)
    {
        bystanderErr = null;
        collectorErr = null;
    }

    // Second attached member so multi-member suspend/resume and backout paths
    // are both exercised while main is in Thread.start.
    bool bystanderJoined = false;
    auto bystander = new Thread({
        try
        {
            r.attach();
            scope (exit) r.detach();
            auto bLive = r.make!(int[])(64);
            foreach (k, ref x; bLive)
                x = 0x3C3C0000 + cast(int) k;
            atomicStore(bystanderReady, true);
            while (!atomicLoad(stop))
            {
                foreach (k, x; bLive)
                    assert(x == 0x3C3C0000 + cast(int) k, "bystander region block freed prematurely");
                Thread.yield();
            }
        }
        catch (Throwable e)
            bystanderErr = e;
    });
    bystander.start();
    scope (exit)
    {
        if (!bystanderJoined)
        {
            atomicStore(stop, true);
            bystander.join();
            bystanderJoined = true;
        }
    }

    bool collectorJoined = false;
    auto collector = new Thread({
        try
        {
            r.attach();
            scope (exit) r.detach();
            atomicStore(collectorReady, true);
            while (!atomicLoad(stop))
            {
                overwriteRegion(r, 32, 40);
                r.collect();
                atomicOp!"+="(regionCols, 1);
            }
        }
        catch (Throwable e)
            collectorErr = e;
    });
    collector.start();
    scope (exit)
    {
        if (!collectorJoined)
        {
            atomicStore(stop, true);
            collector.join();
            collectorJoined = true;
        }
    }

    assert(waitFor(() => atomicLoad(bystanderReady) && atomicLoad(collectorReady)));

    const t0 = MonoTime.currTime;
    size_t pairs = 0;
    while ((pairs < 40 || atomicLoad(regionCols) < 5) && MonoTime.currTime - t0 < 5.seconds)
    {
        const i = cast(int) pairs;
        auto w1 = new Thread({ int v = i; v += 1; });
        auto w2 = new Thread({ int v = i; v += 2; });
        w1.start();
        w2.start();
        w1.join();
        w2.join();
        pairs++;
    }
    const elapsed = MonoTime.currTime - t0;

    atomicStore(stop, true);
    collector.join();
    collectorJoined = true;
    bystander.join();
    bystanderJoined = true;

    assert(collectorErr is null, collectorErr ? collectorErr.msg : "");
    assert(bystanderErr is null, bystanderErr ? bystanderErr.msg : "");
    assert(atomicLoad(regionCols) >= 5, "region collector made insufficient progress");
    assert(elapsed < 10.seconds, "Thread.start + collectRegion stress exceeded 10s bound");
    foreach (k, x; mainLive)
        assert(x == 0x5A5A0000 + cast(int) k, "main region block freed during Thread.start stress");

    // Verify all GC/region/orphan/thread-list locks remain healthy after stress.
    auto probe = r.malloc(64);
    assert(probe !is null && r.owns(probe));
    r.collect();
    GC.collect();
}
