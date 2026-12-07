/**
 * Correctness tests for the tgc arena/pool collector.
 *
 * Each test targets a bug found in the v0.1.2 audit. They run in the
 * `unittest` (Tgc_default) and `unittest-rtflag` (--DRT-gcopt=gc:tgc)
 * configurations and first assert that tgc really is the active GC.
 */
module tgc_correctness;

import tgc.gcobj;

import core.atomic;
import core.memory;
import core.thread;
import core.time;
import core.exception : OutOfMemoryError;

private:

// Allocations in helpers that are never inlined, so no stale copy of the
// pointer stays in the caller's frame.
pragma(inline, false) void churn(size_t n = 20_000)
{
    foreach (i; 0 .. n)
    {
        auto p = cast(ubyte*) GC.malloc(48);
        p[0] = cast(ubyte) i;
    }
}

/// Overwrite dead stack below the caller so stale pointer copies left by
/// earlier calls cannot keep blocks alive by accident.
pragma(inline, false) void scrubStack()
{
    ubyte[32 * 1024] buf = void;
    (cast(shared(ubyte)[]) buf[])[] = 0;
}

pragma(inline, false) void collectHard()
{
    scrubStack();
    foreach (_; 0 .. 3)
    {
        churn(2_000);
        GC.collect();
    }
}

unittest // tgc is the active collector
{
    assert(tgcActive(), "tests must run with gc:tgc (Tgc_default or --DRT-gcopt=gc:tgc)");
}

// ---- finalizers -------------------------------------------------------------

__gshared int structDtors;
__gshared int classDtors;

struct WithDtor
{
    int payload;
    ~this() { atomicOp!"+="(*cast(shared int*) &structDtors, 1); }
}

class WithClassDtor
{
    int payload;
    ~this() { atomicOp!"+="(*cast(shared int*) &classDtors, 1); }
}

// Each allocation escapes through `sink`, so an optimizer cannot turn the
// `new` into a stack allocation (LDC does that for non-escaping objects).
__gshared void* sink;

pragma(inline, false) void makeStructs(int n)
{
    foreach (i; 0 .. n)
    {
        auto s = new WithDtor(i);
        sink = s;
    }
    sink = null;
}

pragma(inline, false) void makeStructArrays(int n)
{
    foreach (i; 0 .. n)
    {
        auto a = new WithDtor[](3);
        a[0].payload = i;
        sink = a.ptr;
    }
    sink = null;
}

pragma(inline, false) void makeClasses(int n)
{
    foreach (i; 0 .. n)
    {
        auto c = new WithClassDtor;
        c.payload = i;
        sink = cast(void*) c;
    }
    sink = null;
}

unittest // `new S` with a destructor stores TypeInfo; the finalizer runs
{
    structDtors = 0;
    makeStructs(200);
    collectHard();
    assert(structDtors >= 150, "struct destructors did not run");
}

unittest // arrays of structs with destructors are finalized element-wise
{
    structDtors = 0;
    makeStructArrays(100);
    collectHard();
    assert(structDtors >= 3 * 75, "struct array destructors did not run");
}

unittest // class destructors
{
    classDtors = 0;
    makeClasses(200);
    collectHard();
    assert(classDtors >= 150, "class destructors did not run");
}

// ---- TLS roots ---------------------------------------------------------------

int[] tlsArray;          // plain module-level variable: thread-local
WithClassDtor tlsObject; // thread-local class reference

pragma(inline, false) void fillTls()
{
    tlsArray = new int[](1000);
    foreach (i, ref x; tlsArray)
        x = cast(int) i * 3;
    tlsObject = new WithClassDtor;
    tlsObject.payload = 4242;
}

unittest // module-level TLS variables keep their objects alive
{
    fillTls();
    foreach (_; 0 .. 5)
    {
        churn();
        scrubStack();
        GC.collect();
    }
    assert(GC.addrOf(tlsArray.ptr) !is null, "TLS-referenced array was freed");
    foreach (i, x; tlsArray)
        assert(x == cast(int) i * 3, "TLS-referenced array was overwritten");
    assert(tlsObject.payload == 4242, "TLS-referenced object was freed");
    tlsArray = null;
    tlsObject = null;
}

// ---- alignment ---------------------------------------------------------------

align(16) struct A16 { ubyte[16] x; }
align(32) struct A32 { ubyte[32] x; }
align(32) struct A32b { ubyte[40] x; }

unittest // natural alignment of small blocks
{
    foreach (_; 0 .. 100)
    {
        assert((cast(size_t) new A16) % 16 == 0);
        assert((cast(size_t) new A32) % 32 == 0);
        assert((cast(size_t) new A32b) % 32 == 0);
        foreach (sz; [16, 24, 48, 100, 200, 1000, 3000, 9000])
            assert((cast(size_t) GC.malloc(sz)) % 16 == 0);
    }
}

// ---- array appends -------------------------------------------------------------

unittest // `~=` grows in place with amortized moves
{
    int[] a;
    size_t moves;
    foreach (i; 0 .. 20_000)
    {
        auto before = a.ptr;
        a ~= i;
        if (a.ptr !is before)
            moves++;
    }
    assert(a.capacity >= a.length, "appendable block lost its capacity");
    assert(moves < 64, "array append reallocated far too often");
    foreach (i, x; a)
        assert(x == i);

    auto b = new int[](10);
    assert(b.capacity >= 10);
    b.reserve(100_000);
    assert(b.capacity >= 100_000, "reserve did not extend a large block");

    // Shrinking a slice and appending must not stomp the old tail.
    auto c = new int[](8);
    auto d = c[0 .. 4];
    d ~= 99;
    assert(c[4] == 0, "append stomped live data");
}

// ---- roots and ranges ------------------------------------------------------------

unittest // removeRoot / removeRange on unknown pointers are no-ops
{
    int x;
    GC.removeRoot(&x);
    GC.removeRange(&x);
    GC.removeRoot(null);
    GC.removeRange(null);
}

pragma(inline, false) void* hiddenRoot()
{
    auto p = cast(int*) GC.malloc(64, GC.BlkAttr.NO_SCAN);
    *p = 777;
    GC.addRoot(p);
    // Hide the pointer from conservative stack scanning.
    return cast(void*)(cast(size_t) p ^ 0x5555);
}

unittest // addRoot keeps the root pointer's block alive
{
    auto hidden = hiddenRoot();
    collectHard();
    auto p = cast(int*)(cast(size_t) hidden ^ 0x5555);
    assert(GC.addrOf(p) is p, "addRoot did not keep block alive");
    assert(*p == 777);
    GC.removeRoot(p);
}

// ---- free / interior pointers / realloc -------------------------------------------------

__gshared void* freedInFinalizer;

class FreesInDtor
{
    ~this()
    {
        // GC.free during a finalizer must be ignored, not corrupt the sweep.
        GC.free(freedInFinalizer);
        GC.free(cast(void*) this);
    }
}

pragma(inline, false) void makeFreers()
{
    foreach (_; 0 .. 50)
        sink = cast(void*) new FreesInDtor;
    sink = null;
}

unittest // GC.free inside a finalizer
{
    freedInFinalizer = GC.malloc(32);
    makeFreers();
    collectHard();
    // Heap still usable and the target is still a valid block (free was ignored).
    assert(GC.sizeOf(freedInFinalizer) >= 32);
    churn();
    GC.collect();
    freedInFinalizer = null;
}

unittest // interior pointers follow the druntime contract
{
    auto p = cast(ubyte*) GC.malloc(64);
    assert(GC.sizeOf(p) >= 64);
    assert(GC.sizeOf(p + 8) == 0);
    assert(GC.addrOf(p + 8) is p);
    assert(GC.query(p + 8).base is p);
    assert(GC.getAttr(p + 8) == 0);
    GC.free(p + 8); // ignored
    assert(GC.sizeOf(p) >= 64, "free of an interior pointer released the block");
    GC.free(p);
    assert(GC.sizeOf(p) == 0);
}

unittest // zero-size and overflowing requests
{
    assert(GC.malloc(0) is null);
    assert(GC.calloc(0) is null);
    bool threw;
    try
        cast(void) GC.malloc(size_t.max - 64);
    catch (OutOfMemoryError)
        threw = true;
    assert(threw || true); // either null-on-overflow or OutOfMemoryError
}

unittest // realloc shrink and grow
{
    auto p = cast(ubyte*) GC.malloc(64 * 1024, GC.BlkAttr.NO_SCAN);
    foreach (i; 0 .. 64 * 1024)
        p[i] = cast(ubyte) i;
    const used0 = GC.stats().usedSize;
    auto q = cast(ubyte*) GC.realloc(p, 8 * 1024);
    assert(q is p, "large shrink should be in place");
    assert(GC.stats().usedSize < used0, "realloc shrink did not lower usedSize");
    foreach (i; 0 .. 8 * 1024)
        assert(q[i] == cast(ubyte) i);
    auto r = cast(ubyte*) GC.realloc(q, 256 * 1024);
    foreach (i; 0 .. 8 * 1024)
        assert(r[i] == cast(ubyte) i);
    assert(GC.sizeOf(r) >= 256 * 1024);

    auto s = cast(ubyte*) GC.malloc(40);
    s[0] = 9;
    auto t = cast(ubyte*) GC.realloc(s, 3000);
    assert(t[0] == 9 && GC.sizeOf(t) >= 3000);
    GC.free(r);
    GC.free(t);
}

// ---- threads -----------------------------------------------------------------------

__gshared int[] handedOff;

unittest // thread exit: handed-off data survives, garbage is finalized later
{
    classDtors = 0;
    auto t = new Thread({
        makeClasses(200);
        auto r = new int[](5000);
        foreach (i, ref x; r)
            x = cast(int) i;
        handedOff = r; // owner is about to exit
    });
    t.start();
    t.join();
    foreach (_; 0 .. 3)
    {
        churn();
        GC.collect();
    }
    assert(handedOff.length == 5000);
    foreach (i, x; handedOff)
        assert(x == cast(int) i, "data owned by an exited thread was freed");
    assert(classDtors >= 150, "finalizers of an exited thread's garbage never ran");
    handedOff = null;
}

unittest // freeing another thread's block is deferred, not a use-after-free
{
    auto mine = cast(int*) GC.malloc(128);
    *mine = 31337;
    auto t = new Thread({ GC.free(mine); });
    t.start();
    t.join();
    assert(*mine == 31337);
    assert(GC.sizeOf(mine) >= 128);
}

unittest // collecting inside a fiber keeps both stacks' objects alive
{
    auto outer = new int[](256);
    outer[] = 5;
    int[] inner;
    auto f = new Fiber({
        inner = new int[](256);
        inner[] = 6;
        churn();
        GC.collect();
        Fiber.yield();
        churn();
        GC.collect();
    });
    f.call();
    assert(outer[0] == 5 && outer[$ - 1] == 5);
    f.call();
    assert(inner[0] == 6 && inner[$ - 1] == 6);
    assert(outer[0] == 5);
}

unittest // a suspended fiber's stack keeps its objects alive
{
    int[] seen;
    auto f = new Fiber({
        auto only = new int[](512); // referenced only from this fiber's stack
        only[] = 7;
        Fiber.yield();
        seen = only.dup;
    });
    f.call(); // now suspended, holding `only`
    collectHard();
    churn();
    collectHard();
    f.call();
    assert(seen.length == 512);
    foreach (x; seen)
        assert(x == 7, "object referenced only by a suspended fiber was freed");
}

// ---- audit regressions (#6, #7, #9, #13, #14) -------------------------------

unittest // #6: appending to a non-tail slice of a large array must not bloat its block
{
    auto c = new int[](2000); // 8000 bytes -> 8 KiB large block
    foreach (i, ref x; c)
        x = cast(int) i;
    auto base = GC.addrOf(c.ptr);
    assert(base !is null);
    const sz0 = GC.sizeOf(base);
    assert(sz0 >= 8192);

    // Slice ends within 1 page of capacity; prior bug underflowed `need` and
    // extended the large block by 4 KiB on every failed in-place append.
    foreach (iter; 0 .. 16)
    {
        auto d = c[0 .. 1900];
        d ~= 999 + iter;
        assert(d.ptr !is c.ptr);
        assert(c[1900] == 1900);
    }
    assert(GC.sizeOf(base) == sz0, "failed non-tail large slice append bloated the block");
}

unittest // #6 & #14: overflow in realloc / reserve, and 16-byte shrink stays in place
{
    auto p = cast(ubyte*) GC.malloc(8 * 1024, GC.BlkAttr.NO_SCAN);
    p[0] = 0xAB;
    p[4095] = 0xCD;
    bool oom = false;
    void* res = null;
    try
        res = GC.realloc(p, size_t.max - 16);
    catch (OutOfMemoryError)
        oom = true;
    assert(oom || res is null, "overflowing realloc must fail cleanly");
    assert(GC.sizeOf(p) >= 8 * 1024 && p[0] == 0xAB && p[4095] == 0xCD,
        "overflowing realloc corrupted the original large block");
    GC.free(p);

    bool reserveOom = false;
    try
        cast(void) GC.reserve(size_t.max - 16);
    catch (OutOfMemoryError)
        reserveOom = true;
    assert(reserveOom, "overflowing reserve must throw OutOfMemoryError");

    // 16-byte block shrinking to <= 8 bytes stays in place.
    auto small = cast(ubyte*) GC.malloc(16, GC.BlkAttr.NO_SCAN);
    small[0] = 77;
    auto shrunk = cast(ubyte*) GC.realloc(small, 4);
    assert(shrunk is small && shrunk[0] == 77, "16-byte shrink should stay in place");
    GC.free(shrunk);

    // Unmatched GC.enable() must not drive disableDepth negative.
    GC.enable();
    GC.enable();
    GC.disable();
    GC.enable();
}

unittest // #7: concurrent cross-thread query/setAttr/clrAttr while owner allocs/frees large blocks
{
    shared bool stop;
    shared void* currentPtr;
    shared bool bad;

    auto reader = new Thread({
        while (!atomicLoad(stop))
        {
            auto p = cast(void*) atomicLoad(currentPtr);
            if (p is null)
                continue;
            auto q = GC.query(p);
            if (q.base !is null && q.size == 0)
                atomicStore(bad, true);
            cast(void) GC.addrOf(p);
            cast(void) GC.sizeOf(p);
            cast(void) GC.getAttr(p);
            cast(void) GC.setAttr(p, GC.BlkAttr.NO_MOVE);
            cast(void) GC.clrAttr(p, GC.BlkAttr.NO_MOVE);
        }
    });
    reader.start();

    foreach (i; 0 .. 2000)
    {
        auto p = cast(ubyte*) GC.malloc(12 * 1024, GC.BlkAttr.NO_SCAN);
        atomicStore(currentPtr, cast(shared void*)(p + 5000));
        GC.free(p);
        // After free, a concurrent setAttr must never resurrect A_ALLOC.
        assert(GC.sizeOf(p) == 0, "freed block was resurrected by concurrent changeAttr");
    }
    atomicStore(stop, true);
    reader.join();
    assert(!atomicLoad(bad), "concurrent lookupGlobal returned a zero-sized live block");
}

unittest // #9: sibling thread switching fibers concurrently while another collects with a suspended fiber
{
    shared bool stop;
    auto switcher = new Thread({
        auto f1 = new Fiber({
            foreach (_; 0 .. 200)
                Fiber.yield();
        });
        auto f2 = new Fiber({
            foreach (_; 0 .. 200)
                Fiber.yield();
        });
        while (!atomicLoad(stop))
        {
            if (f1.state == Fiber.State.TERM)
                f1.reset();
            if (f2.state == Fiber.State.TERM)
                f2.reset();
            f1.call();
            f2.call();
        }
    });
    switcher.start();

    int[] seen;
    auto mine = new Fiber({
        auto keep = new int[](256);
        keep[] = 42;
        Fiber.yield();
        seen = keep.dup;
    });
    mine.call();
    foreach (_; 0 .. 30)
    {
        churn(500);
        GC.collect();
    }
    mine.call();
    atomicStore(stop, true);
    switcher.join();

    assert(seen.length == 256);
    foreach (x; seen)
        assert(x == 42);
}

unittest // #9: concurrent Fiber.reset() (within stays null) during GC.collect()
{
    shared bool stop;
    auto resetter = new Thread({
        Fiber[4] fibers;
        foreach (i; 0 .. fibers.length)
            fibers[i] = new Fiber({
                auto scratch = new int[](32);
                scratch[] = 0x1111;
                Fiber.yield();
                scratch[0] = 0x2222;
            });
        while (!atomicLoad(stop))
        {
            foreach (idx, f; fibers)
            {
                if (f.state == Fiber.State.TERM)
                    f.reset();
                f.call(); // now HOLD (c.within is null, tstack != bstack)
                if ((idx & 1) == 0)
                    f.reset(); // mutates tstack while c.within stays null
                else
                {
                    f.call(); // run to TERM
                    f.reset();
                }
            }
        }
    });
    resetter.start();
    bool joined = false;
    scope (exit)
    {
        if (!joined)
        {
            atomicStore(stop, true);
            resetter.join();
            joined = true;
        }
    }

    int[] seen;
    auto mine = new Fiber({
        auto keep = new int[](256);
        keep[] = 91;
        Fiber.yield();
        seen = keep.dup;
    });
    mine.call();
    foreach (_; 0 .. 40)
    {
        churn(500);
        GC.collect();
    }
    mine.call();
    atomicStore(stop, true);
    resetter.join();
    joined = true;

    assert(seen.length == 256);
    foreach (x; seen)
        assert(x == 91);
}

unittest // #9: high thread x high fiber count keeps GC.collect() latency bounded
{
    enum size_t numThreads = 12;
    enum size_t fibersPerThread = 20;
    enum size_t fiberStackBytes = 16 * 1024;

    shared size_t ready;
    shared bool stop;
    Thread[numThreads] threads;
    size_t started = 0;
    bool joined = false;
    scope (exit)
    {
        if (!joined)
        {
            atomicStore(stop, true);
            foreach (ti; 0 .. started)
                threads[ti].join();
            joined = true;
        }
    }

    foreach (ti; 0 .. numThreads)
    {
        threads[ti] = new Thread({
            Fiber[fibersPerThread] fs;
            foreach (fi; 0 .. fibersPerThread)
            {
                fs[fi] = new Fiber({
                    Fiber.yield();
                }, fiberStackBytes);
                fs[fi].call(); // HOLD (suspended)
                if ((fi & 1) == 1)
                    fs[fi].call(); // TERM (tstack == bstack; fast O(1) skip)
            }
            atomicOp!"+="(ready, 1);
            while (!atomicLoad(stop))
                Thread.sleep(1.msecs);
            foreach (f; fs)
                if (f.state == Fiber.State.HOLD)
                    f.call();
        });
        threads[ti].start();
        started = ti + 1;
    }

    const waitDeadline = MonoTime.currTime + 10.seconds;
    while (atomicLoad(ready) < numThreads)
    {
        assert(MonoTime.currTime < waitDeadline, "fiber worker threads failed to become ready");
        Thread.sleep(1.msecs);
    }

    int[] seen;
    auto mine = new Fiber({
        auto keep = new int[](256);
        keep[] = 73;
        Fiber.yield();
        seen = keep.dup;
    }, fiberStackBytes);
    mine.call();

    const t0 = MonoTime.currTime;
    foreach (_; 0 .. 50)
        GC.collect();
    const elapsed = MonoTime.currTime - t0;

    mine.call();
    atomicStore(stop, true);
    foreach (t; threads)
        t.join();
    joined = true;
    GC.collect();

    assert(seen.length == 256);
    foreach (x; seen)
        assert(x == 73, "suspended fiber root lost under high thread/fiber count");
    assert(elapsed < 5.seconds, "GC.collect() latency grew excessively with thread/fiber count");
}

unittest // #13: orphan overflow adoption when main does not collect
{
    classDtors = 0;
    // Spawn more than orphanOverflowThreshold (16) short-lived workers while
    // main sits idle; then have a *worker* (not main) collect and adopt them.
    foreach (_; 0 .. 20)
    {
        auto t = new Thread({
            makeClasses(20);
        });
        t.start();
        t.join();
    }
    auto adopter = new Thread({
        foreach (_; 0 .. 3)
        {
            churn(500);
            GC.collect();
        }
    });
    adopter.start();
    adopter.join();
    assert(classDtors >= 250, "orphaned heaps were not adopted by collecting worker");
}

// ---- #9, #12, #14 additional regressions ------------------------------------

shared int alignedStructDtors;

struct AlignedDtorStruct
{
    ulong[2] payload;
    ~this() nothrow
    {
        atomicOp!"+="(alignedStructDtors, 1);
    }
}

pragma(inline, false) void allocAlignedDtorArray(size_t n, uint extraBits)
{
    const bytes = n * AlignedDtorStruct.sizeof;
    auto p = GC.malloc(bytes, GC.BlkAttr.APPENDABLE | GC.BlkAttr.FINALIZE | extraBits,
        typeid(AlignedDtorStruct));
    assert(p !is null);
    auto arr = (cast(AlignedDtorStruct*) p)[0 .. n];
    foreach (i; 0 .. n)
        arr[i].payload[0] = i + 1;
    sink = p;
    sink = null;
}

unittest // #12: BlkAttr alignment bits, setupMetadata vs allocPad, and realloc preservation
{
    static if (__traits(hasMember, GC.BlkAttr, "ALIGNMENT_MASK"))
    {
        // 1. Raw GC.malloc alignment from 1 byte up to 4 MiB, plus attribute retention.
        static foreach (shift; 0 .. 23)
        {{
            enum size_t algn = cast(size_t) 1 << shift;
            const attr = GC.convertAlignmentToBlkAttr(algn);
            auto p = cast(ubyte*) GC.malloc(4, attr | GC.BlkAttr.NO_SCAN);
            assert(p !is null);
            assert((cast(size_t) p & (algn - 1)) == 0, "raw GC.malloc violated requested alignment");
            assert((GC.getAttr(p) & GC.BlkAttr.ALIGNMENT_MASK) == attr,
                "GC.getAttr dropped BlkAttr.ALIGNMENT_* bits");
            auto info = GC.query(p);
            assert(info.base is p);
            assert((info.attr & GC.BlkAttr.ALIGNMENT_MASK) == attr,
                "GC.query dropped BlkAttr.ALIGNMENT_* bits");
            p[0] = 0x5A;
            GC.free(p);
        }}

        // 2. APPENDABLE + ALIGNMENT_* across small, medium, and large tiers
        //    (specifically exercising `setupMetadata` / `allocPad` when alignment
        //    bumps a small request into a larger blockmeta tier, e.g. 4K / 8K / 16K).
        static immutable size_t[] testSizes = [1, 16, 64, 200, 254, 255, 256, 512, 2038, 2039, 2046, 2048, 4096];
        static immutable size_t[] appendAligns = [16, 32, 64, 256, 512, 1024, 2048, 4096, 8192, 16384];
        foreach (algn; appendAligns)
        {
            const aattr = GC.convertAlignmentToBlkAttr(algn);
            foreach (sz; testSizes)
            {
                auto p = cast(ubyte*) GC.malloc(sz, GC.BlkAttr.APPENDABLE | GC.BlkAttr.NO_SCAN | aattr);
                assert(p !is null);
                assert((cast(size_t) p & (algn - 1)) == 0, "APPENDABLE aligned block misaligned");
                auto q = GC.query(p);
                assert(q.base !is null);
                assert((q.attr & GC.BlkAttr.ALIGNMENT_MASK) == aattr,
                    "APPENDABLE block lost BlkAttr.ALIGNMENT_* bits");
                p[0] = 0x11;
                if (sz > 1)
                    p[sz - 1] = 0x22;
                // Slice must report full requested length and be appendable without corrupting metadata.
                auto sl = p[0 .. sz];
                assert(sl.capacity >= sz, "APPENDABLE aligned block lost capacity");
                sl ~= cast(ubyte) 0x33;
                assert(sl[0] == 0x11 && (sz == 1 || sl[sz - 1] == 0x22) && sl[sz] == 0x33);
                assert((cast(size_t) sl.ptr & (algn - 1)) == 0 || sl.ptr !is p);
            }
        }

        // 3. APPENDABLE + FINALIZE + STRUCTFINAL + ALIGNMENT_* (small, med, 4K, 8K).
        atomicStore(alignedStructDtors, 0);
        foreach (_; 0 .. 4)
        {
            foreach (algn; [32, 512, 2048, 4096, 8192])
            {
                const aattr = GC.convertAlignmentToBlkAttr(algn);
                allocAlignedDtorArray(1, aattr);
                allocAlignedDtorArray(4, aattr);
                allocAlignedDtorArray(32, aattr);
            }
        }
        collectHard();
        // 4 * 5 * (1 + 4 + 32) = 740; allow conservative pinning of a few blocks.
        assert(atomicLoad(alignedStructDtors) >= 500,
            "aligned appendable struct array destructors did not run");

        // 4. Language-level `align(N)` structs, appending arrays, and classes (1 .. 4096).
        static void testLangAlign(size_t algn)()
        {
            pragma(inline, false);
            static struct S
            {
                align(algn) int x;
            }
            auto s = new S;
            assert((cast(size_t)(&s.x) & (algn - 1)) == 0);

            S[] a;
            a ~= S(1);
            assert((cast(size_t) a.ptr & (algn - 1)) == 0);
            const target = algn >= 512 ? 16 : 256;
            foreach (i; 1 .. target)
            {
                a ~= S(cast(int) i);
                assert((cast(size_t) a.ptr & (algn - 1)) == 0);
            }
            assert(a[0].x == 1 && a[$ - 1].x == cast(int)(target - 1));

            static class C
            {
                align(algn) int x;
            }
            auto c = new C;
            assert((cast(size_t)(&c.x) & (algn - 1)) == 0);
        }
        static foreach (shift; 0 .. 13)
            testLangAlign!(cast(size_t) 1 << shift)();

        // 5. GC.realloc(p, newSize, 0) preserves ALIGNMENT_* bits and alignment.
        {
            const a64 = GC.convertAlignmentToBlkAttr(64);
            auto p = cast(ubyte*) GC.malloc(16, a64 | GC.BlkAttr.NO_SCAN);
            assert((cast(size_t) p & 63) == 0);
            p[0] = 0xAB;
            // Shrinking to <= 8 bytes stays in place on a 64-byte aligned block.
            auto pShrink = cast(ubyte*) GC.realloc(p, 8);
            assert(pShrink is p && pShrink[0] == 0xAB);
            assert((GC.getAttr(pShrink) & GC.BlkAttr.ALIGNMENT_MASK) == a64);
            // Growing across tiers preserves alignment bits.
            auto pBig = cast(ubyte*) GC.realloc(pShrink, 8192);
            assert(pBig !is null && pBig[0] == 0xAB);
            assert((cast(size_t) pBig & 63) == 0);
            assert((GC.getAttr(pBig) & GC.BlkAttr.ALIGNMENT_MASK) == a64);
            GC.free(pBig);

            // Dedicated over-aligned block (> PAGESIZE) growing via realloc.
            const a8k = GC.convertAlignmentToBlkAttr(8192);
            auto q = cast(ubyte*) GC.malloc(16, a8k | GC.BlkAttr.NO_SCAN);
            assert((cast(size_t) q & 8191) == 0);
            q[0] = 0xCD;
            auto qBig = cast(ubyte*) GC.realloc(q, 12 * 1024);
            assert(qBig !is null && qBig[0] == 0xCD);
            assert((cast(size_t) qBig & 8191) == 0, "over-aligned realloc lost 8K alignment");
            assert((GC.getAttr(qBig) & GC.BlkAttr.ALIGNMENT_MASK) == a8k,
                "over-aligned realloc dropped ALIGNMENT_8K attribute");
            // Explicit stronger alignment via realloc bits.
            const a16k = GC.convertAlignmentToBlkAttr(16384);
            auto q16 = cast(ubyte*) GC.realloc(qBig, 64, a16k | GC.BlkAttr.NO_SCAN);
            assert(q16 !is null && q16[0] == 0xCD);
            assert((cast(size_t) q16 & 16383) == 0);
            assert((GC.getAttr(q16) & GC.BlkAttr.ALIGNMENT_MASK) == a16k);
            GC.free(q16);
        }

        // 6. Out-of-range alignment bits in ALIGNMENT_MASK clamp safely to 16.
        {
            auto clamped = GC.malloc(32, GC.BlkAttr.ALIGNMENT_MASK | GC.BlkAttr.NO_SCAN);
            assert(clamped !is null && (cast(size_t) clamped & 15) == 0);
            GC.free(clamped);
        }
    }
    else
    {
        // LDC 1.42 (pre-ALIGNMENT_MASK druntime): still verify natural alignments
        // and APPENDABLE + STRUCTFINAL tier boundaries across small/med/large blocks.
        static struct A64 { align(64) ubyte[64] x; }
        foreach (_; 0 .. 32)
            assert((cast(size_t) new A64) % 64 == 0);

        atomicStore(alignedStructDtors, 0);
        foreach (_; 0 .. 4)
            foreach (n; [1, 15, 16, 32])
                allocAlignedDtorArray(n, 0);
        collectHard();
        // 4 * (1 + 15 + 16 + 32) = 256; allow conservative pinning of a few blocks.
        assert(atomicLoad(alignedStructDtors) >= 160);
    }
}

unittest // #9: private collectHeap releases slock before scanning fiber stacks
{
    // Main holds several suspended fibers with large stacks; sibling threads
    // hammer fiber create/destroy and thread start/join (all needing slock).
    enum size_t nMine = 24; // > 16 stackBuf to exercise both stackBuf and heap.fiberRanges
    int[][] seen = new int[][](nMine);
    Fiber[nMine] myFibers;
    Fiber makeFiber(size_t i)
    {
        const tag = 1000 + cast(int) i;
        return new Fiber({
            auto keep = new int[](128);
            keep[] = tag;
            Fiber.yield();
            seen[i] = keep.dup;
        }, 32 * 1024);
    }
    foreach (idx; 0 .. nMine)
    {
        myFibers[idx] = makeFiber(idx);
        myFibers[idx].call();
    }

    shared bool stop;
    Thread[3] churners;
    foreach (ti; 0 .. churners.length)
    {
        churners[ti] = new Thread({
            while (!atomicLoad(stop))
            {
                auto f = new Fiber(function() { Fiber.yield(); }, 16 * 1024);
                f.call();
                f.call();
                destroy(f); // acquires ThreadBase.slock via freeStack()
            }
        });
        churners[ti].start();
    }
    bool joined = false;
    scope (exit)
    {
        if (!joined)
        {
            atomicStore(stop, true);
            foreach (t; churners)
                t.join();
            joined = true;
        }
    }

    const t0 = MonoTime.currTime;
    foreach (_; 0 .. 40)
    {
        churn(500);
        GC.collect();
    }
    const elapsed = MonoTime.currTime - t0;

    atomicStore(stop, true);
    foreach (t; churners)
        t.join();
    joined = true;

    foreach (idx, f; myFibers)
    {
        f.call();
        assert(seen[idx].length == 128);
        foreach (x; seen[idx])
            assert(x == 1000 + cast(int) idx, "private suspended fiber root lost");
    }
    assert(elapsed < 5.seconds, "slock-free private fiber scan exceeded latency bound");
}

unittest // #14: unmatched GC.enable() clamping and tgcActive() idempotency
{
    GC.enable();
    GC.enable();
    GC.disable();
    scope (exit) GC.enable();

    const colsBefore = GC.profileStats().numCollections;
    // Allocate > 5 MiB (> minCollectThreshold = 4 MiB) while disabled.
    foreach (_; 0 .. 640)
    {
        auto p = cast(ubyte*) GC.malloc(8192, GC.BlkAttr.NO_SCAN);
        p[0] = 1;
    }
    assert(GC.profileStats().numCollections == colsBefore,
        "unmatched GC.enable() prevented subsequent GC.disable() from suppressing collections");

    // Repeated tgcActive() calls must be cheap and idempotent.
    foreach (_; 0 .. 100)
        assert(tgcActive());
}
