/**
 * Opt-in thread-local garbage collector (`tgc`).
 *
 * Each attached thread owns a private heap made of OS-backed pools
 * (see `core.internal.gc.impl.tgc.pool`). Collection marks and sweeps only
 * the calling thread's heap, from that thread's registers, stack, the
 * stacks of fibers it is nested in, suspended fibers' saved stacks, TLS,
 * and the global roots/ranges. It never calls `thread_suspendAll`, so a worker collecting
 * never pauses the UI thread.
 *
 * Allocation:
 *   - Small blocks (<= 2048 bytes) come from power-of-two size classes
 *     (16 .. 2048). Each class keeps a cursor on one page with a free list,
 *     so the fast path is a pointer pop plus one attribute-byte store: no
 *     lock, no atomic, no syscall.
 *   - Large blocks are page runs inside a pool; very large ones get a
 *     dedicated pool that is unmapped when the block dies.
 *   - Lookup of any pointer is a binary search over the heap's sorted pool
 *     index, then a page-table read and a shift.
 *
 * Marking uses an explicit mark stack and per-pool mark bitmaps, so a
 * collection is O(live words + heap pages).
 *
 * Array appends store the used length in the block exactly like druntime's
 * conservative GC (`core.internal.gc.blockmeta`), so `~=` grows in place.
 *
 * Cross-thread rules (v1):
 *   - A block is owned by the heap that allocated it. Only the owner's roots
 *     keep it alive. Pin a block you hand to another thread with
 *     `GC.addRoot` (global roots are scanned by every heap) until the
 *     receiver is done with it, or keep an owner-side reference.
 *   - `GC.free` of another thread's block is deferred: the owner reclaims it
 *     at its next collection once it is unreachable. Nothing is ever written
 *     into a foreign block, so there is no use-after-free on the free path.
 *   - When a thread exits, its heap is not freed. Its pools are handed to
 *     the main thread's heap, which finalizes and reclaims whatever is
 *     unreachable at its next collection.
 *
 * Select with `--DRT-gcopt=gc:tgc`. Informal side-name: "realtime GC".
 *
 * Copyright: Copyright dlang-supplemental contributors 2026.
 * License:   $(HTTP www.boost.org/LICENSE_1_0.txt, Boost License 1.0).
 */
module core.internal.gc.impl.tgc.gc;

import core.gc.gcinterface;

import core.internal.container.array;
import core.internal.spinlock;
import core.internal.traits : externDFunc;
import core.internal.gc.impl.tgc.pool;

import core.atomic;
import core.checkedint : addu;
import core.thread.threadbase : ThreadBase;
import core.thread.context : StackContext;
import core.time : MonoTime, Duration;

import cstdlib = core.stdc.stdlib : malloc;
import core.stdc.string : memcpy, memset;
static import core.memory;

extern (C) noreturn onInvalidMemoryOperationError(void* pretend_sideffect = null, string file = __FILE__, size_t line = __LINE__) @trusted pure nothrow @nogc;
extern (C) void rt_finalizeFromGC(void* p, size_t size, uint attr, const(TypeInfo) typeInfo) nothrow;
extern (C) int rt_hasFinalizerInSegment(void* p, size_t size, const(TypeInfo) typeInfo, const scope void[] segment) nothrow;

private alias ScanDg = void delegate(void* pstart, void* pend) nothrow;
private alias StackShellDg = void delegate(void* sp) nothrow;
/// Spills callee-saved registers onto the stack, then calls the delegate
/// with the resulting stack pointer (druntime's own collector uses this).
private alias callWithStackShell = externDFunc!("core.thread.osthread.callWithStackShell",
    void function(scope StackShellDg) nothrow);
/// Scans the TLS blocks of one thread (druntime `rt.tlsgc`).
private alias rt_tlsgc_scan = externDFunc!("rt.tlsgc.scan",
    void function(void*, scope ScanDg) nothrow);

/// Index of a (possibly non-public) ThreadBase field, for read-only access.
private enum tbField(string name) = () {
    int r = -1;
    static foreach (i; 0 .. ThreadBase.tupleof.length)
        static if (__traits(identifier, ThreadBase.tupleof[i]) == name)
            r = i;
    return r;
}();

static assert(tbField!"m_curr" >= 0 && tbField!"m_tlsrtdata" >= 0,
    "druntime ThreadBase layout changed; update tgc stack/TLS scanning");

/// Minimum bytes allocated between automatic collections of one heap.
private enum size_t minCollectThreshold = 4 * 1024 * 1024;

private struct BinCursor
{
    void* free;
    Pool* pool;
}

private struct PageRef
{
    Pool* pool;
    size_t pg;
}

private struct ScanRange
{
    void* pbot;
    void* ptop;
}

private struct ThreadHeap
{
    BinCursor[NBINS] cur;
    OsVec!PageRef[NBINS] partial;
    PoolIndex index;
    OsVec!ScanRange stack;

    size_t usedBytes;        /// bytes in allocated blocks (block granularity)
    size_t poolPages;        /// pages mapped for this heap
    ulong allocatedTotal;    /// bytes handed out on this thread since start
    size_t allocSinceCollect;
    size_t threshold;
    size_t numCollections;
    size_t deferredForeignFrees;

    bool collecting;
    bool inFinalizer;
    ThreadHeap* nextOrphan;

    static ThreadHeap* create() nothrow @nogc
    {
        auto h = cast(ThreadHeap*) osAlloc(roundUpPages(ThreadHeap.sizeof));
        h.threshold = minCollectThreshold;
        return h;
    }

    void destroyEmpty() nothrow @nogc
    {
        foreach (ref l; partial)
            l.release();
        index.pools.release();
        stack.release();
        osFree(&this, roundUpPages(ThreadHeap.sizeof));
    }
}

// ---------------------------------------------------------------------------
// Global state
// ---------------------------------------------------------------------------

/// Calling thread's heap (D TLS).
private ThreadHeap* tlsHeap;

/// All pools of all heaps, for resolving pointers owned by another thread.
/// Lives in OS memory: static data is a GC root range, and the index's
/// min/max bounds are pool addresses that would otherwise pin blocks.
private __gshared PoolIndex* globalIndexStorage;

private ref PoolIndex globalIndex() nothrow @nogc
{
    return *globalIndexStorage;
}
private __gshared SpinLock globalLock = SpinLock(SpinLock.Contention.brief);

/// Heap of the thread that initialized the GC; adopts exiting threads' pools.
private __gshared ThreadHeap* mainHeap;
private __gshared ThreadHeap* orphanList;
private shared size_t orphanCount;

private shared int disableDepth;

private shared size_t statCollections;
private shared long statTotalTicks; // nanoseconds
private shared long statMaxTicks;   // nanoseconds

private void registerPool(ThreadHeap* heap, Pool* pool) nothrow @nogc
{
    pool.heap = heap;
    heap.index.insert(pool);
    heap.poolPages += pool.npages;
    globalLock.lock();
    globalIndex.insert(pool);
    globalLock.unlock();
}

private void unregisterPool(ThreadHeap* heap, Pool* pool) nothrow @nogc
{
    heap.index.remove(pool);
    heap.poolPages -= pool.npages;
    globalLock.lock();
    globalIndex.remove(pool);
    globalLock.unlock();
    pool.destroy();
}

private ThreadHeap* currentHeap() nothrow @nogc
{
    if (auto h = tlsHeap)
        return h;
    auto h = ThreadHeap.create();
    tlsHeap = h;
    if (mainHeap is null)
        mainHeap = h;
    if (auto t = ThreadBase.getThis())
        t.tlsGCData() = h;
    return h;
}

// register GC in C constructor
private pragma(crt_constructor) void gc_tgc_ctor()
{
    globalIndexStorage = cast(PoolIndex*) osAlloc(roundUpPages(PoolIndex.sizeof));
    _d_register_tgc_gc();
}

extern (C) void _d_register_tgc_gc()
{
    import core.gc.registry;
    registerGCFactory("tgc", &initialize, &threadInitHook);
}

private void threadInitHook(ThreadBase base) nothrow @nogc
{
    if (tlsHeap !is null)
        base.tlsGCData() = tlsHeap;
}

private __gshared bool tgcInitialized;

/// True once the runtime has selected and constructed `tgc` as the active GC.
extern (C) bool tgc_isActive() nothrow @nogc
{
    return tgcInitialized;
}

private GC initialize()
{
    import core.lifetime : emplace;

    tgcInitialized = true;

    auto gc = cast(ThreadGC) cstdlib.malloc(__traits(classInstanceSize, ThreadGC));
    if (!gc)
        onOutOfMemoryError();

    return emplace(gc);
}

private void adjustAttrs(ref uint attrs, const TypeInfo ti) nothrow @nogc
{
    if ((attrs & BlkAttr.FINALIZE) && ti !is null && typeid(ti) is typeid(TypeInfo_Struct))
        attrs |= BlkAttr.STRUCTFINAL;
    else
        attrs &= ~BlkAttr.STRUCTFINAL;
}

/// Writes finalizer/array metadata into a fresh block (druntime convention)
/// and returns the user-visible part.
private void[] setupMetadata(void[] block, uint bits, size_t padding, size_t used, const TypeInfo ti) nothrow
{
    import core.internal.gc.blockmeta : __setBlockFinalizerInfo, __setArrayAllocLengthImpl, __arrayStart;

    BlkInfo info;
    info.base = block.ptr;
    info.size = block.length;
    info.attr = bits;
    __setBlockFinalizerInfo(info, ti);
    if (bits & BlkAttr.APPENDABLE)
    {
        const tiSize = (bits & BlkAttr.STRUCTFINAL) ? (void*).sizeof : 0;
        __setArrayAllocLengthImpl(info, used, false, size_t.max, tiSize);
        return __arrayStart(info)[0 .. block.length - padding];
    }
    return block.ptr[0 .. block.length - padding];
}

/// Readers/writer spin lock for global roots and ranges: collections from
/// many threads scan them concurrently; add/remove is rare.
private struct RWSpin
{
    shared int state; // > 0: readers, -1: writer

    void rlock() nothrow @nogc
    {
        for (;;)
        {
            const s = atomicLoad(state);
            if (s >= 0 && cas(&state, s, s + 1))
                return;
            spinPause();
        }
    }

    void runlock() nothrow @nogc
    {
        atomicOp!"-="(state, 1);
    }

    void wlock() nothrow @nogc
    {
        while (!cas(&state, 0, -1))
            spinPause();
    }

    void wunlock() nothrow @nogc
    {
        atomicStore(state, 0);
    }
}

private void spinPause() nothrow @nogc
{
    import core.thread.osthread : Thread;
    Thread.yield();
}

/// Block descriptor returned by lookups.
private struct Blk
{
    Pool* pool;
    void* base;
    size_t size;
    size_t gran;
    size_t page;

    @property ubyte attr() const nothrow @nogc { return pool.attr[gran]; }
}

/**
 * Thread-local GC implementation.
 *
 * Also known informally as a "realtime GC" because collection does not
 * globally stop-the-world; the name registered with the runtime is `tgc`.
 */
class ThreadGC : GC
{
    Array!Root roots;
    Array!Range ranges;
    RWSpin rootsLock;

    this()
    {
        cast(void) currentHeap();
    }

    ~this()
    {
    }

    void enable()
    {
        atomicOp!"-="(disableDepth, 1);
    }

    void disable()
    {
        atomicOp!"+="(disableDepth, 1);
    }

    void collect() nothrow
    {
        collectHeap(currentHeap());
    }

    void minimize() nothrow
    {
        auto heap = currentHeap();
        if (heap.collecting || heap.inFinalizer)
            return;
        // Release pools with no live blocks (keep one for reuse).
        size_t kept = 0;
        for (size_t i = 0; i < heap.index.pools.len;)
        {
            auto pool = heap.index.pools.ptr[i];
            if (pool.freePages == pool.npages && (pool.dedicated || kept++ > 0))
            {
                dropPoolFromCursors(heap, pool);
                unregisterPool(heap, pool);
                continue;
            }
            i++;
        }
    }

    uint getAttr(void* p) nothrow
    {
        Blk b;
        if (!p)
            return 0;
        if (lookupLocal(p, b))
            return b.base is p ? (b.attr & A_MASK) : 0;
        globalLock.lock();
        uint r = 0;
        if (lookupGlobal(p, b) && b.base is p)
            r = b.attr & A_MASK;
        globalLock.unlock();
        return r;
    }

    uint setAttr(void* p, uint mask) nothrow
    {
        return changeAttr(p, cast(ubyte)(mask & A_MASK), true);
    }

    uint clrAttr(void* p, uint mask) nothrow
    {
        return changeAttr(p, cast(ubyte)(mask & A_MASK), false);
    }

    void* malloc(size_t size, uint bits, const TypeInfo ti) nothrow
    {
        import core.internal.gc.blockmeta : __allocPad;

        if (!size)
            return null;
        adjustAttrs(bits, ti);
        const padding = __allocPad(size, bits);
        bool overflow;
        const needed = addu(size, padding, overflow);
        if (overflow)
            return null;
        size_t bsz = void;
        auto p = allocBlock(currentHeap(), needed, bits, bsz);
        auto ret = setupMetadata(p[0 .. bsz], bits, padding, size, ti);
        if (!(bits & BlkAttr.NO_SCAN))
            memset(ret.ptr + size, 0, ret.length - size);
        return ret.ptr;
    }

    BlkInfo qalloc(size_t size, uint bits, const scope TypeInfo ti) nothrow
    {
        BlkInfo r;
        if (!size)
            return r;
        size_t bsz = void;
        r.base = allocBlock(currentHeap(), size, bits, bsz);
        if (!(bits & BlkAttr.NO_SCAN))
            memset(r.base + size, 0, bsz - size);
        r.size = bsz;
        r.attr = bits;
        return r;
    }

    void* calloc(size_t size, uint bits, const TypeInfo ti) nothrow
    {
        import core.internal.gc.blockmeta : __allocPad;

        if (!size)
            return null;
        adjustAttrs(bits, ti);
        const padding = __allocPad(size, bits);
        bool overflow;
        const needed = addu(size, padding, overflow);
        if (overflow)
            return null;
        size_t bsz = void;
        auto p = allocBlock(currentHeap(), needed, bits, bsz);
        auto ret = setupMetadata(p[0 .. bsz], bits, padding, size, ti);
        if (bits & BlkAttr.NO_SCAN)
            memset(ret.ptr, 0, size);
        else
            memset(ret.ptr, 0, ret.length);
        return ret.ptr;
    }

    void* realloc(void* p, size_t size, uint bits, const TypeInfo ti) nothrow
    {
        if (bits & (BlkAttr.APPENDABLE | BlkAttr.FINALIZE))
            onInvalidMemoryOperationError();
        if (!size)
        {
            if (p)
                free(p);
            return null;
        }
        if (!p)
            return malloc(size, bits, ti);

        auto heap = currentHeap();
        if (heap.inFinalizer)
            onInvalidMemoryOperationError();

        enum uint strip = BlkAttr.APPENDABLE | BlkAttr.FINALIZE | BlkAttr.STRUCTFINAL;
        Blk b;
        if (!lookupLocal(p, b))
        {
            // Foreign block: copy into this heap; the owner reclaims the old one.
            globalLock.lock();
            const found = lookupGlobal(p, b) && b.base is p;
            const osz = b.size;
            const oattr = found ? b.attr & A_MASK : 0;
            globalLock.unlock();
            if (!found)
                return null;
            auto np = malloc(size, bits ? bits : (oattr & ~strip), ti);
            memcpy(np, p, size < osz ? size : osz);
            return np;
        }
        if (b.base !is p)
            return null;
        if (!bits)
            bits = b.attr & A_MASK & ~strip;

        if (b.size <= MAX_SMALL)
        {
            if (size <= b.size && size > b.size / 2)
            {
                b.pool.attr[b.gran] = cast(ubyte)(A_ALLOC | (bits & A_MASK));
                if (!(bits & BlkAttr.NO_SCAN))
                    memset(p + size, 0, b.size - size);
                return p;
            }
        }
        else if (size > MAX_SMALL)
        {
            const want = roundUpPages(size) / PAGESIZE;
            const have = b.size / PAGESIZE;
            auto pool = b.pool;
            const pg = b.page;
            if (want <= have)
            {
                // Shrink in place: release the tail pages.
                foreach (k; pg + want .. pg + have)
                {
                    pool.kind[k] = PG_FREE;
                    pool.info[k] = 0;
                }
                pool.freePages += have - want;
                pool.info[pg] = cast(uint) want;
                heap.usedBytes -= (have - want) * PAGESIZE;
                pool.attr[b.gran] = cast(ubyte)(A_ALLOC | (bits & A_MASK));
                if (!(bits & BlkAttr.NO_SCAN))
                    memset(p + size, 0, want * PAGESIZE - size);
                return p;
            }
            if (growInPlace(heap, pool, pg, have, want - have))
            {
                pool.attr[b.gran] = cast(ubyte)(A_ALLOC | (bits & A_MASK));
                if (!(bits & BlkAttr.NO_SCAN))
                    memset(p + b.size, 0, want * PAGESIZE - b.size);
                return p;
            }
        }

        auto np = malloc(size, bits, ti);
        memcpy(np, p, size < b.size ? size : b.size);
        freeLocal(heap, b);
        return np;
    }

    size_t extend(void* p, size_t minsize, size_t maxsize, const TypeInfo ti) nothrow
    {
        auto heap = currentHeap();
        Blk b;
        if (!p || !lookupLocal(p, b) || b.base !is p || b.size <= MAX_SMALL)
            return 0;
        auto pool = b.pool;
        const have = b.size / PAGESIZE;
        const minPages = roundUpPages(minsize) / PAGESIZE;
        const maxPages = roundUpPages(maxsize) / PAGESIZE;
        size_t avail = 0;
        for (size_t k = b.page + have; k < pool.npages && pool.kind[k] == PG_FREE && avail < maxPages; k++)
            avail++;
        if (avail < minPages || avail == 0)
            return 0;
        if (!growInPlace(heap, pool, b.page, have, avail))
            return 0;
        if (!(b.attr & BlkAttr.NO_SCAN))
            memset(p + b.size, 0, avail * PAGESIZE);
        return (have + avail) * PAGESIZE;
    }

    size_t reserve(size_t size) nothrow
    {
        if (!size)
            return 0;
        auto heap = currentHeap();
        auto npages = roundUpPages(size) / PAGESIZE;
        if (npages < POOL_MIN_PAGES)
            npages = POOL_MIN_PAGES;
        auto pool = Pool.create(npages, false);
        registerPool(heap, pool);
        return npages * PAGESIZE;
    }

    void free(void* p) nothrow @nogc
    {
        if (!p)
            return;
        auto heap = tlsHeap;
        if (heap is null)
            return; // nothing owned here; a foreign free is only a hint
        if (heap.inFinalizer)
            return;
        Blk b;
        if (!lookupLocal(p, b))
        {
            // Foreign or unknown block: never touch it. The owner reclaims
            // it at its next collection once it is unreachable.
            heap.deferredForeignFrees++;
            return;
        }
        if (b.base !is p)
            return; // interior pointer: no action (druntime contract)
        freeLocal(heap, b);
    }

    void* addrOf(void* p) nothrow @nogc
    {
        Blk b;
        if (!p)
            return null;
        if (lookupLocal(p, b))
            return b.base;
        globalLock.lock();
        void* r = lookupGlobal(p, b) ? b.base : null;
        globalLock.unlock();
        return r;
    }

    size_t sizeOf(void* p) nothrow @nogc
    {
        Blk b;
        if (!p)
            return 0;
        if (lookupLocal(p, b))
            return b.base is p ? b.size : 0;
        globalLock.lock();
        size_t r = (lookupGlobal(p, b) && b.base is p) ? b.size : 0;
        globalLock.unlock();
        return r;
    }

    BlkInfo query(void* p) nothrow
    {
        BlkInfo info;
        Blk b;
        if (!p)
            return info;
        bool ok = lookupLocal(p, b);
        if (!ok)
        {
            globalLock.lock();
            ok = lookupGlobal(p, b);
            if (ok)
            {
                info.base = b.base;
                info.size = b.size;
                info.attr = b.attr & A_MASK;
            }
            globalLock.unlock();
            return info;
        }
        info.base = b.base;
        info.size = b.size;
        info.attr = b.attr & A_MASK;
        return info;
    }

    core.memory.GC.Stats stats() @trusted nothrow @nogc
    {
        core.memory.GC.Stats s;
        auto h = tlsHeap;
        if (h is null)
            return s;
        s.usedSize = h.usedBytes;
        const mapped = h.poolPages * PAGESIZE;
        s.freeSize = mapped > h.usedBytes ? mapped - h.usedBytes : 0;
        s.allocatedInCurrentThread = h.allocatedTotal;
        return s;
    }

    core.memory.GC.ProfileStats profileStats() @trusted nothrow @nogc
    {
        import core.time : dur;

        core.memory.GC.ProfileStats s;
        s.numCollections = atomicLoad(statCollections);
        const total = dur!"nsecs"(atomicLoad(statTotalTicks));
        const maxp = dur!"nsecs"(atomicLoad(statMaxTicks));
        // Collections are per-thread: the pause is the collection itself and
        // it only pauses the calling thread.
        s.totalCollectionTime = total;
        s.totalPauseTime = total;
        s.maxCollectionTime = maxp;
        s.maxPauseTime = maxp;
        return s;
    }

    void addRoot(void* p) nothrow @nogc
    {
        if (!p)
            return;
        rootsLock.wlock();
        roots.insertBack(Root(p));
        rootsLock.wunlock();
    }

    void removeRoot(void* p) nothrow @nogc
    {
        rootsLock.wlock();
        foreach (ref r; roots)
        {
            if (r is p)
            {
                r = roots.back;
                roots.popBack();
                break;
            }
        }
        rootsLock.wunlock();
    }

    @property RootIterator rootIter() return @nogc
    {
        return &rootsApply;
    }

    private int rootsApply(scope int delegate(ref Root) nothrow dg)
    {
        rootsLock.rlock();
        scope (exit) rootsLock.runlock();
        foreach (ref r; roots)
            if (auto result = dg(r))
                return result;
        return 0;
    }

    void addRange(void* p, size_t sz, const TypeInfo ti = null) nothrow @nogc
    {
        if (!p || !sz)
            return;
        rootsLock.wlock();
        ranges.insertBack(Range(p, p + sz, cast() ti));
        rootsLock.wunlock();
    }

    void removeRange(void* p) nothrow @nogc
    {
        rootsLock.wlock();
        foreach (ref r; ranges)
        {
            if (r.pbot is p)
            {
                r = ranges.back;
                ranges.popBack();
                break;
            }
        }
        rootsLock.wunlock();
    }

    @property RangeIterator rangeIter() return @nogc
    {
        return &rangesApply;
    }

    private int rangesApply(scope int delegate(ref Range) nothrow dg)
    {
        rootsLock.rlock();
        scope (exit) rootsLock.runlock();
        foreach (ref r; ranges)
            if (auto result = dg(r))
                return result;
        return 0;
    }

    void runFinalizers(const scope void[] segment) nothrow
    {
        import core.internal.gc.blockmeta : __getBlockFinalizerInfo;

        auto heap = currentHeap();
        if (heap.collecting)
            return;
        heap.inFinalizer = true;
        foreach (pi; 0 .. heap.index.pools.len)
        {
            auto pool = heap.index.pools.ptr[pi];
            foreach (pg; 0 .. pool.npages)
            {
                if (!pool.hasFinal[pg])
                    continue;
                forEachBlockInPage(pool, pg, (void* base, size_t size, size_t gran) nothrow {
                    const a = pool.attr[gran];
                    if ((a & A_ALLOC) && (a & BlkAttr.FINALIZE))
                    {
                        auto ti = __getBlockFinalizerInfo(base, size, a & A_MASK);
                        if (rt_hasFinalizerInSegment(base, size, ti, segment))
                        {
                            finalizeBlock(base, size, a);
                            pool.attr[gran] = cast(ubyte)(a & ~BlkAttr.FINALIZE);
                        }
                    }
                });
            }
        }
        heap.inFinalizer = false;
    }

    bool inFinalizer() nothrow @nogc @safe
    {
        return (() @trusted { auto h = tlsHeap; return h !is null && h.inFinalizer; })();
    }

    ulong allocatedInCurrentThread() nothrow
    {
        auto h = tlsHeap;
        return h ? h.allocatedTotal : 0;
    }

    // ARRAY FUNCTIONS (same in-block metadata as the conservative GC)

    void[] getArrayUsed(void* ptr, bool atomic = false) nothrow
    {
        import core.internal.gc.blockmeta : __arrayAllocLength, __arrayAllocLengthAtomic, __arrayStart;

        BlkInfo info;
        bool local;
        if (!arrayInfo(ptr, info, local))
            return null;
        const used = atomic ? __arrayAllocLengthAtomic(info) : __arrayAllocLength(info);
        return __arrayStart(info)[0 .. used];
    }

    bool expandArrayUsed(void[] slice, size_t newUsed, bool atomic = false) nothrow @trusted
    {
        import core.internal.gc.blockmeta : __arrayStart, LARGEPAD;
        import core.internal.gc.blockmeta : __setArrayAllocLengthImpl;

        if (newUsed < slice.length)
            return false;
        BlkInfo info;
        bool local;
        if (!arrayInfo(slice.ptr, info, local) || !local)
            return false; // foreign blocks are never resized by non-owners

        const offset = slice.ptr - __arrayStart(info);
        newUsed += offset;
        const existingUsed = slice.length + offset;
        const tiSize = (info.attr & BlkAttr.STRUCTFINAL) ? size_t.sizeof : 0;
        if (__setArrayAllocLengthImpl(info, newUsed, atomic, existingUsed, tiSize))
            return true;
        if (info.size < PAGESIZE)
            return false;
        // Large block: try to grow into following free pages.
        const need = newUsed - (info.size - LARGEPAD);
        const ext = extend(info.base, need, need + (newUsed >> 1), null);
        if (!ext)
            return false;
        info.size = ext;
        return __setArrayAllocLengthImpl(info, newUsed, atomic, existingUsed, tiSize);
    }

    size_t reserveArrayCapacity(void[] slice, size_t request, bool atomic = false) nothrow @trusted
    {
        import core.internal.gc.blockmeta : __arrayStart, __arrayAllocLength, __arrayAllocLengthAtomic, __arrayAllocCapacity;

        BlkInfo info;
        bool local;
        if (!arrayInfo(slice.ptr, info, local))
            return 0;
        const offset = slice.ptr - __arrayStart(info);
        request += offset;
        const existingUsed = slice.length + offset;
        const blockUsed = atomic ? __arrayAllocLengthAtomic(info) : __arrayAllocLength(info);
        if (existingUsed != blockUsed)
            return 0;
        auto cap = __arrayAllocCapacity(info);
        if (cap < request)
        {
            if (!local || info.size < PAGESIZE)
                return 0;
            const need = request - cap;
            const ext = extend(info.base, need, need, null);
            if (!ext)
                return 0;
            info.size = ext;
            cap = __arrayAllocCapacity(info);
        }
        return cap - offset;
    }

    bool shrinkArrayUsed(void[] slice, size_t existingUsed, bool atomic = false) nothrow
    {
        import core.internal.gc.blockmeta : __arrayStart, __setArrayAllocLengthImpl;

        if (existingUsed < slice.length)
            return false;
        BlkInfo info;
        bool local;
        if (!arrayInfo(slice.ptr, info, local) || !local)
            return false;
        const offset = slice.ptr - __arrayStart(info);
        existingUsed += offset;
        const newUsed = slice.length + offset;
        const tiSize = (info.attr & BlkAttr.STRUCTFINAL) ? size_t.sizeof : 0;
        return __setArrayAllocLengthImpl(info, newUsed, atomic, existingUsed, tiSize);
    }

    void initThread(ThreadBase t) nothrow @nogc
    {
        if (tlsHeap !is null)
            t.tlsGCData() = tlsHeap;
    }

    void cleanupThread(ThreadBase t) nothrow @nogc
    {
        // Runs on the exiting thread. Blocks may still be referenced by other
        // threads (results handed off, message queues), so nothing is freed
        // here: the pools are handed to the main heap, which finalizes and
        // reclaims whatever is unreachable at its next collection.
        ThreadHeap* h = (ThreadBase.getThis() is t) ? tlsHeap : cast(ThreadHeap*) t.tlsGCData();
        if (h is null)
            return;
        if (tlsHeap is h)
            tlsHeap = null;
        t.tlsGCData() = null;
        if (h is mainHeap)
            return;
        foreach (ref c; h.cur)
            c = BinCursor.init;
        globalLock.lock();
        h.nextOrphan = orphanList;
        orphanList = h;
        globalLock.unlock();
        atomicOp!"+="(orphanCount, 1);
    }

private:

    // -- lookup ------------------------------------------------------------

    pragma(inline, true)
    static bool lookupLocal(void* p, out Blk b) nothrow @nogc
    {
        auto heap = tlsHeap;
        if (heap is null)
            return false;
        auto pool = heap.index.find(p);
        if (pool is null)
            return false;
        b.pool = pool;
        return pool.locate(p, b.base, b.size, b.gran, b.page);
    }

    /// Caller holds globalLock.
    static bool lookupGlobal(void* p, out Blk b) nothrow @nogc
    {
        auto pool = globalIndex.find(p);
        if (pool is null)
            return false;
        b.pool = pool;
        return pool.locate(p, b.base, b.size, b.gran, b.page);
    }

    uint changeAttr(void* p, ubyte mask, bool set) nothrow
    {
        Blk b;
        if (!p)
            return 0;
        if (lookupLocal(p, b))
        {
            if (b.base !is p)
                return 0;
            auto a = b.pool.attr[b.gran];
            a = set ? cast(ubyte)(a | mask) : cast(ubyte)(a & ~mask);
            b.pool.attr[b.gran] = a;
            if (set && (mask & BlkAttr.FINALIZE))
                b.pool.hasFinal[b.page] = 1;
            return a & A_MASK;
        }
        globalLock.lock();
        scope (exit) globalLock.unlock();
        if (!lookupGlobal(p, b) || b.base !is p)
            return 0;
        auto ap = cast(shared(ubyte)*) &b.pool.attr[b.gran];
        ubyte oldv, newv;
        do
        {
            oldv = atomicLoad(*ap);
            newv = set ? cast(ubyte)(oldv | mask) : cast(ubyte)(oldv & ~mask);
        }
        while (!cas(ap, oldv, newv));
        if (set && (mask & BlkAttr.FINALIZE))
            atomicStore(*cast(shared(ubyte)*) &b.pool.hasFinal[b.page], cast(ubyte) 1);
        return newv & A_MASK;
    }

    /// Block info for an APPENDABLE block (base pointer may be interior).
    static bool arrayInfo(void* p, out BlkInfo info, out bool local) nothrow
    {
        Blk b;
        if (!p)
            return false;
        local = lookupLocal(p, b);
        if (!local)
        {
            globalLock.lock();
            const ok = lookupGlobal(p, b);
            const a = ok ? b.attr : 0;
            globalLock.unlock();
            if (!ok || !(a & BlkAttr.APPENDABLE))
                return false;
            info.base = b.base;
            info.size = b.size;
            info.attr = a & A_MASK;
            return true;
        }
        const a = b.attr;
        if (!(a & BlkAttr.APPENDABLE))
            return false;
        info.base = b.base;
        info.size = b.size;
        info.attr = a & A_MASK;
        return true;
    }

    // -- allocation --------------------------------------------------------

    void* allocBlock(ThreadHeap* heap, size_t needed, uint bits, out size_t bsz) nothrow
    {
        if (heap.inFinalizer)
            onInvalidMemoryOperationError();
        if (needed <= MAX_SMALL)
        {
            const bin = binOfGran[(needed - 1) >> GRAN_SHIFT];
            auto c = &heap.cur[bin];
            void* p = c.free;
            if (p is null)
                p = refill(heap, bin);
            c.free = *cast(void**) p;
            auto pool = c.pool;
            const off = cast(size_t)(p - pool.base);
            pool.attr[off >> GRAN_SHIFT] = cast(ubyte)(A_ALLOC | (bits & A_MASK));
            if (bits & BlkAttr.FINALIZE)
                pool.hasFinal[off >> PAGE_SHIFT] = 1;
            bsz = binSize[bin];
            heap.usedBytes += bsz;
            heap.allocatedTotal += bsz;
            return p;
        }
        return allocLarge(heap, needed, bits, bsz);
    }

    void maybeCollect(ThreadHeap* heap) nothrow
    {
        if (heap.allocSinceCollect >= heap.threshold && atomicLoad(disableDepth) <= 0)
            collectHeap(heap);
    }

    /// Slow path: give bin `bin` a page with free slots; returns first slot.
    void* refill(ThreadHeap* heap, uint bin) nothrow
    {
        maybeCollect(heap);
        auto c = &heap.cur[bin];
        const sh = binShift[bin];
        const cs = binSize[bin];
        const perPage = PAGESIZE >> sh;
        const step = cs >> GRAN_SHIFT;

        while (heap.partial[bin].len)
        {
            auto r = heap.partial[bin].pop();
            auto pool = r.pool;
            pool.listed[r.pg] = 0;
            if (pool.kind[r.pg] != bin)
                continue;
            // Build the page-local free list from the attribute bytes.
            void* list = null;
            size_t nfree = 0;
            auto pbase = pool.base + r.pg * PAGESIZE;
            const g0 = r.pg * GRANS_PER_PAGE;
            for (size_t i = perPage; i-- > 0;)
            {
                if (pool.attr[g0 + i * step] & A_ALLOC)
                    continue;
                auto slot = pbase + (i << sh);
                *cast(void**) slot = list;
                list = slot;
                nfree++;
            }
            if (list is null)
                continue;
            heap.allocSinceCollect += nfree * cs;
            c.free = list;
            c.pool = pool;
            return list;
        }

        // Fresh page.
        PageRef r = takePages(heap, 1);
        auto pool = r.pool;
        pool.kind[r.pg] = cast(ubyte) bin;
        pool.info[r.pg] = 0;
        pool.hasFinal[r.pg] = 0;
        auto pbase = pool.base + r.pg * PAGESIZE;
        void* list = null;
        for (size_t i = perPage; i-- > 0;)
        {
            auto slot = pbase + (i << sh);
            *cast(void**) slot = list;
            list = slot;
        }
        heap.allocSinceCollect += PAGESIZE;
        c.free = list;
        c.pool = pool;
        return list;
    }

    /// Reserve `n` contiguous free pages (state left PG_FREE for caller).
    PageRef takePages(ThreadHeap* heap, size_t n) nothrow
    {
        const bool dedicate = n > POOL_MIN_PAGES / 2;
        if (!dedicate)
        {
            foreach (pi; 0 .. heap.index.pools.len)
            {
                auto pool = heap.index.pools.ptr[pi];
                if (pool.dedicated)
                    continue;
                const pg = pool.findFreeRun(n);
                if (pg < pool.npages)
                {
                    pool.freePages -= n;
                    return PageRef(pool, pg);
                }
            }
        }
        size_t np;
        if (dedicate)
            np = n;
        else
        {
            np = heap.poolPages / 2;
            if (np < POOL_MIN_PAGES)
                np = POOL_MIN_PAGES;
            if (np > POOL_MAX_PAGES)
                np = POOL_MAX_PAGES;
        }
        auto pool = Pool.create(np, dedicate);
        registerPool(heap, pool);
        pool.freePages -= n;
        if (n == 1)
            pool.searchHint = 1;
        return PageRef(pool, 0);
    }

    void* allocLarge(ThreadHeap* heap, size_t needed, uint bits, out size_t bsz) nothrow
    {
        if (needed > size_t.max / 2)
            onOutOfMemoryError();
        maybeCollect(heap);
        const n = roundUpPages(needed) / PAGESIZE;
        if (n > uint.max)
            onOutOfMemoryError();
        auto r = takePages(heap, n);
        auto pool = r.pool;
        pool.kind[r.pg] = PG_LARGE;
        pool.info[r.pg] = cast(uint) n;
        foreach (k; 1 .. n)
        {
            pool.kind[r.pg + k] = PG_CONT;
            pool.info[r.pg + k] = cast(uint) k;
        }
        pool.attr[r.pg * GRANS_PER_PAGE] = cast(ubyte)(A_ALLOC | (bits & A_MASK));
        pool.hasFinal[r.pg] = (bits & BlkAttr.FINALIZE) ? 1 : 0;
        bsz = n * PAGESIZE;
        heap.usedBytes += bsz;
        heap.allocatedTotal += bsz;
        heap.allocSinceCollect += bsz;
        return pool.base + r.pg * PAGESIZE;
    }

    bool growInPlace(ThreadHeap* heap, Pool* pool, size_t pg, size_t have, size_t extra) nothrow @nogc
    {
        if (pool.dedicated || pg + have + extra > pool.npages)
            return false;
        foreach (k; pg + have .. pg + have + extra)
            if (pool.kind[k] != PG_FREE)
                return false;
        foreach (k; pg + have .. pg + have + extra)
        {
            pool.kind[k] = PG_CONT;
            pool.info[k] = cast(uint)(k - pg);
        }
        pool.freePages -= extra;
        pool.info[pg] = cast(uint)(have + extra);
        heap.usedBytes += extra * PAGESIZE;
        heap.allocatedTotal += extra * PAGESIZE;
        heap.allocSinceCollect += extra * PAGESIZE;
        return true;
    }

    void freeLocal(ThreadHeap* heap, ref Blk b) nothrow @nogc
    {
        auto pool = b.pool;
        pool.attr[b.gran] = 0;
        heap.usedBytes -= b.size;
        const k = pool.kind[b.page];
        if (k < NBINS)
        {
            auto c = &heap.cur[k];
            if (c.pool is pool && c.free !is null
                && ((cast(size_t)(c.free - pool.base)) >> PAGE_SHIFT) == b.page)
            {
                *cast(void**) b.base = c.free;
                c.free = b.base;
            }
            else if (!pool.listed[b.page])
            {
                pool.listed[b.page] = 1;
                heap.partial[k].push(PageRef(pool, b.page));
            }
            return;
        }
        releaseLarge(heap, pool, b.page);
    }

    void releaseLarge(ThreadHeap* heap, Pool* pool, size_t pg) nothrow @nogc
    {
        const n = pool.info[pg];
        foreach (k; pg .. pg + n)
        {
            pool.kind[k] = PG_FREE;
            pool.info[k] = 0;
        }
        pool.attr[pg * GRANS_PER_PAGE] = 0;
        pool.hasFinal[pg] = 0;
        pool.freePages += n;
        if (pg < pool.searchHint)
            pool.searchHint = pg;
        if (pool.dedicated)
            unregisterPool(heap, pool);
    }

    static void dropPoolFromCursors(ThreadHeap* heap, Pool* pool) nothrow @nogc
    {
        foreach (ref c; heap.cur)
            if (c.pool is pool)
                c = BinCursor.init;
        foreach (ref l; heap.partial)
            for (size_t i = 0; i < l.len;)
            {
                if (l.ptr[i].pool is pool)
                    l.removeAt(i);
                else
                    i++;
            }
    }

    // -- collection --------------------------------------------------------

    void adoptOrphans(ThreadHeap* heap) nothrow @nogc
    {
        globalLock.lock();
        auto list = orphanList;
        orphanList = null;
        foreach (i; 0 .. globalIndex.pools.len)
        {
            // Re-own every pool whose heap is on the orphan list.
            auto pool = globalIndex.pools.ptr[i];
            for (auto o = list; o; o = o.nextOrphan)
                if (pool.heap is o)
                {
                    pool.heap = heap;
                    break;
                }
        }
        globalLock.unlock();
        while (list)
        {
            auto o = list;
            list = o.nextOrphan;
            foreach (pi; 0 .. o.index.pools.len)
            {
                auto pool = o.index.pools.ptr[pi];
                heap.index.insert(pool);
                heap.poolPages += pool.npages;
                // Their small pages get partial-list entries in the sweep.
            }
            heap.usedBytes += o.usedBytes;
            o.destroyEmpty();
            atomicOp!"-="(orphanCount, 1);
        }
    }

    void collectHeap(ThreadHeap* heap) nothrow
    {
        if (heap.collecting || heap.inFinalizer)
            return;
        auto self = ThreadBase.getThis();
        if (self is null)
            return; // unattached thread: no stack bounds, never collect

        const t0 = MonoTime.currTime;
        heap.collecting = true;

        if (heap is mainHeap && atomicLoad(orphanCount))
            adoptOrphans(heap);

        // Cursors and partial lists are rebuilt by the sweep.
        foreach (ref c; heap.cur)
            c = BinCursor.init;
        foreach (ref l; heap.partial)
            l.len = 0;

        foreach (pi; 0 .. heap.index.pools.len)
            heap.index.pools.ptr[pi].clearMarks();

        // Roots: registers + stacks of this thread (current context chain).
        callWithStackShell((void* sp) nothrow {
            auto ctx = self.tupleof[tbField!"m_curr"];
            if (ctx !is null)
            {
                scanRange(heap, sp, ctx.bstack);
                for (auto w = ctx.within; w !is null; w = w.within)
                    if (w.tstack && w.bstack)
                        scanRange(heap, w.tstack, w.bstack);
            }
            drain(heap);
        });

        // Roots: suspended fibers (not running on any thread). Any of them
        // may be resumed on this thread and hold this heap's blocks.
        scanSuspendedFibers(heap);
        drain(heap);

        // Roots: this thread's TLS.
        if (auto tlsData = self.tupleof[tbField!"m_tlsrtdata"])
            rt_tlsgc_scan(tlsData, (void* b, void* e) nothrow { scanRange(heap, b, e); });
        drain(heap);

        // Roots: global roots and ranges (static data, addRoot, addRange).
        rootsLock.rlock();
        foreach (ref r; roots)
            markCandidate(heap, r.proot);
        foreach (ref r; ranges)
            scanRange(heap, r.pbot, r.ptop);
        rootsLock.runlock();
        drain(heap);

        sweep(heap);

        heap.numCollections++;
        heap.allocSinceCollect = 0;
        heap.threshold = heap.usedBytes > minCollectThreshold ? heap.usedBytes : minCollectThreshold;
        heap.collecting = false;

        const ticks = (MonoTime.currTime - t0).total!"nsecs";
        atomicOp!"+="(statCollections, 1);
        atomicOp!"+="(statTotalTicks, ticks);
        for (;;)
        {
            const m = atomicLoad(statMaxTicks);
            if (ticks <= m || cas(&statMaxTicks, m, ticks))
                break;
        }
    }

    static void scanSuspendedFibers(ThreadHeap* heap) nothrow
    {
        static if (__traits(compiles, __traits(getMember, ThreadBase, "sm_cbeg"))
            && __traits(compiles, __traits(getMember, ThreadBase, "sm_tbeg"))
            && __traits(compiles, __traits(getMember, ThreadBase, "slock").lock_nothrow())
            && tbField!"next" >= 0)
        {
            static bool running(StackContext* c) nothrow @nogc
            {
                for (ThreadBase t = __traits(getMember, ThreadBase, "sm_tbeg"); t !is null;
                    t = t.tupleof[tbField!"next"])
                    for (auto w = t.tupleof[tbField!"m_curr"]; w !is null; w = w.within)
                        if (w is c)
                            return true;
                return false;
            }

            auto lock = __traits(getMember, ThreadBase, "slock");
            lock.lock_nothrow();
            for (StackContext* c = __traits(getMember, ThreadBase, "sm_cbeg"); c !is null; c = c.next)
            {
                if (c.tstack is null || c.bstack is null || c.tstack is c.bstack)
                    continue;
                if (running(c))
                    continue;
                scanRange(heap, c.tstack, c.bstack);
            }
            lock.unlock_nothrow();
        }
    }

    pragma(inline, true)
    static void scanRange(ThreadHeap* heap, void* pbot, void* ptop) nothrow @nogc
    {
        if (pbot is null || ptop is null)
            return;
        if (pbot > ptop)
        {
            auto t = pbot;
            pbot = ptop;
            ptop = t;
        }
        enum mask = (void*).sizeof - 1;
        auto p = cast(void**)((cast(size_t) pbot + mask) & ~mask);
        auto e = cast(void**)(cast(size_t) ptop & ~mask);
        const lo = heap.index.minAddr;
        const hi = heap.index.maxAddr;
        for (; p < e; ++p)
        {
            auto v = *p;
            if (v >= lo && v < hi)
                markCandidate(heap, v);
        }
    }

    pragma(inline, true)
    static void markCandidate(ThreadHeap* heap, void* v) nothrow @nogc
    {
        auto pool = heap.index.find(v);
        if (pool is null)
            return;
        void* base;
        size_t size, gran, pg;
        if (!pool.locate(v, base, size, gran, pg))
            return;
        if (pool.testSetMark(gran))
            return;
        if (!(pool.attr[gran] & BlkAttr.NO_SCAN))
            heap.stack.push(ScanRange(base, base + size));
    }

    static void drain(ThreadHeap* heap) nothrow @nogc
    {
        while (heap.stack.len)
        {
            auto r = heap.stack.pop();
            scanRange(heap, r.pbot, r.ptop);
        }
    }

    static void finalizeBlock(void* base, size_t size, ubyte a) nothrow
    {
        import core.internal.gc.blockmeta : __getBlockFinalizerInfo, __trimExtents;

        const attr = a & A_MASK;
        auto ti = __getBlockFinalizerInfo(base, size, attr);
        void* q = base;
        size_t sz = size;
        __trimExtents(q, sz, attr);
        rt_finalizeFromGC(q, sz, attr, ti);
    }

    static void forEachBlockInPage(Pool* pool, size_t pg, scope void delegate(void*, size_t, size_t) nothrow dg) nothrow
    {
        const k = pool.kind[pg];
        if (k < NBINS)
        {
            const sh = binShift[k];
            const step = (cast(size_t) 1 << sh) >> GRAN_SHIFT;
            const per = PAGESIZE >> sh;
            auto pbase = pool.base + pg * PAGESIZE;
            foreach (i; 0 .. per)
                dg(pbase + (i << sh), cast(size_t) 1 << sh, pg * GRANS_PER_PAGE + i * step);
        }
        else if (k == PG_LARGE)
            dg(pool.base + pg * PAGESIZE, cast(size_t) pool.info[pg] * PAGESIZE, pg * GRANS_PER_PAGE);
    }

    void sweep(ThreadHeap* heap) nothrow
    {
        // Pass 1: run finalizers of unreachable blocks while every block is
        // still intact (a finalizer may read other garbage).
        heap.inFinalizer = true;
        foreach (pi; 0 .. heap.index.pools.len)
        {
            auto pool = heap.index.pools.ptr[pi];
            foreach (pg; 0 .. pool.npages)
            {
                if (!pool.hasFinal[pg])
                    continue;
                forEachBlockInPage(pool, pg, (void* base, size_t size, size_t gran) nothrow {
                    const a = pool.attr[gran];
                    if ((a & A_ALLOC) && (a & BlkAttr.FINALIZE) && !pool.isMarked(gran))
                        finalizeBlock(base, size, a);
                });
            }
        }
        heap.inFinalizer = false;

        // Pass 2: free unmarked blocks, return empty pages, rebuild partial lists.
        for (size_t pi = 0; pi < heap.index.pools.len;)
        {
            auto pool = heap.index.pools.ptr[pi];
            size_t pg = 0;
            while (pg < pool.npages)
            {
                const k = pool.kind[pg];
                if (k < NBINS)
                {
                    const sh = binShift[k];
                    const step = (cast(size_t) 1 << sh) >> GRAN_SHIFT;
                    const per = PAGESIZE >> sh;
                    const g0 = pg * GRANS_PER_PAGE;
                    size_t live = 0, nfree = 0;
                    ubyte fin = 0;
                    foreach (i; 0 .. per)
                    {
                        const g = g0 + i * step;
                        const a = pool.attr[g];
                        if (a & A_ALLOC)
                        {
                            if (pool.isMarked(g))
                            {
                                live++;
                                fin |= a & BlkAttr.FINALIZE;
                                continue;
                            }
                            pool.attr[g] = 0;
                            heap.usedBytes -= cast(size_t) 1 << sh;
                        }
                        nfree++;
                    }
                    if (live == 0)
                    {
                        pool.kind[pg] = PG_FREE;
                        pool.listed[pg] = 0;
                        pool.hasFinal[pg] = 0;
                        pool.freePages++;
                        if (pg < pool.searchHint)
                            pool.searchHint = pg;
                    }
                    else
                    {
                        pool.hasFinal[pg] = fin;
                        if (nfree)
                        {
                            pool.listed[pg] = 1;
                            heap.partial[k].push(PageRef(pool, pg));
                        }
                        else
                            pool.listed[pg] = 0;
                    }
                    pg++;
                }
                else if (k == PG_LARGE)
                {
                    const n = pool.info[pg];
                    const g = pg * GRANS_PER_PAGE;
                    if ((pool.attr[g] & A_ALLOC) && !pool.isMarked(g))
                    {
                        heap.usedBytes -= n * PAGESIZE;
                        if (pool.dedicated)
                        {
                            pool.attr[g] = 0;
                            break; // whole pool dies below
                        }
                        releaseLarge(heap, pool, pg);
                    }
                    pg += n;
                }
                else
                    pg++;
            }
            if (pool.dedicated && !(pool.attr[0] & A_ALLOC))
            {
                unregisterPool(heap, pool);
                continue; // same index now holds the next pool
            }
            pi++;
        }
    }
}
