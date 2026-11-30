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
