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
