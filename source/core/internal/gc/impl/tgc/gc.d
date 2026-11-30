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
 * Partitioned shared regions:
 *   - A region is a heap shared by an explicit set of member threads
 *     (many-to-many: a thread may join several regions). Region blocks live
 *     in their own pools, allocated under the region's lock, so private
 *     heaps keep their lock-free fast path.
 *   - Collecting a region suspends only its member threads (never other
 *     threads), scans their registers, stacks, TLS and private heaps plus
 *     global roots and orphaned heaps, resumes them, then sweeps the region.
 *   - A private collection never frees region blocks, and a region
 *     collection never frees private blocks.
 *
 * Cross-thread rules:
 *   - Data that several threads use belongs in a region they all joined.
 *     Only members' roots and private heaps keep region blocks alive.
 *     Region blocks may point to other region blocks of the same region;
 *     they keep private blocks alive only if those are also reachable from
 *     their owner (or pinned with `GC.addRoot`).
 *   - A private block is owned by the heap that allocated it. Pin a private
 *     block you hand to another thread with `GC.addRoot` until the receiver
 *     is done with it, or keep an owner-side reference.
 *   - `GC.free` of another thread's private block is deferred: the owner
 *     reclaims it at its next collection once it is unreachable.
 *   - When a thread exits it leaves its regions, and its private heap is
 *     handed to the main thread's heap, which finalizes and reclaims
 *     whatever is unreachable at its next collection.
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
import core.thread.osthread : Thread;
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

/// Suspends one thread the way `thread_suspendAll` does (registers and
/// stack top saved for scanning). Used for region collections only.
private alias druntimeSuspend = externDFunc!("core.thread.osthread.suspend",
    bool function(Thread) nothrow @nogc);
/// Resumes a thread suspended by `druntimeSuspend`.
private alias druntimeResume = externDFunc!("core.thread.osthread.resume",
    void function(ThreadBase) nothrow @nogc);

version (Darwin)
    private enum bool suspendIsAsync = false;
else version (Solaris)
    private enum bool suspendIsAsync = false;
else version (Posix)
{
    private enum bool suspendIsAsync = true;
    import core.sys.posix.semaphore : sem_t, sem_wait;
    import core.stdc.errno : errno, EINTR;
    /// Posted by druntime's suspend signal handler once a thread is parked.
    import core.demangle : mangle;
    pragma(mangle, mangle!sem_t("core.thread.osthread.suspendCount"))
    extern (C) extern __gshared sem_t druntimeSuspendCount;
}
else
    private enum bool suspendIsAsync = false;

// ---------------------------------------------------------------------------
// druntime block-metadata compatibility (2.112 vs 2.114+ alignment-aware API)
// ---------------------------------------------------------------------------

private static import bm = core.internal.gc.blockmeta;

private enum bool alignedBlockMeta = __traits(hasMember, bm, "__setBlockMetaInfo");

/// Requested block alignment from `BlkAttr.ALIGNMENT_*` bits (16 when none).
pragma(inline, true)
private size_t blockAlignment(uint bits) nothrow @nogc pure
{
    static if (__traits(hasMember, BlkAttr, "ALIGNMENT_MASK"))
    {
        const a = bits & BlkAttr.ALIGNMENT_MASK;
        if (a <= BlkAttr.ALIGNMENT_16)
            return 16;
        return core.memory.GC.convertBlkAttrToAlignment(cast(BlkAttr) a);
    }
    else
        return 16;
}

pragma(inline, true)
private size_t allocPad(size_t size, size_t alignment, uint bits) nothrow pure
{
    static if (alignedBlockMeta)
        return bm.__allocPad(size, alignment, bits);
    else
        return bm.__allocPad(size, bits);
}

private void setBlockMeta(ref BlkInfo info, const TypeInfo ti, size_t alignment) nothrow
{
    static if (alignedBlockMeta)
        bm.__setBlockMetaInfo(info, ti, alignment);
    else
        bm.__setBlockFinalizerInfo(info, ti);
}

private bool setArrayUsed(ref BlkInfo info, size_t newUsed, bool atomic, size_t oldUsed, size_t tiSize) nothrow
{
    static if (alignedBlockMeta)
        return bm.__setArrayAllocLength(info, newUsed, atomic, oldUsed, tiSize);
    else
        return bm.__setArrayAllocLengthImpl(info, newUsed, atomic, oldUsed, tiSize);
}

pragma(inline, true)
private size_t largePad(void* base) nothrow @nogc pure
{
    static if (alignedBlockMeta)
        return bm.LARGEPAD(base);
    else
        return bm.LARGEPAD;
}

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

    /// Held while the pool set (index) changes. Region collectors take it
    /// before suspending the owner, so a suspended owner never leaves its
    /// index half-updated. Uncontended except during a region collection.
    SpinLock structLock;
    /// Non-null for a region's heap.
    Region* region;
    /// Allocation target override for the owning thread (`Region.enter`).
    Region* redirect;
    /// Regions the owning thread is a member of.
    OsVec!(Region*) regions;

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
        regions.release();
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
/// Heaps of exited threads waiting for `mainHeap` to adopt them.
/// Guarded by `orphanLock`.
private __gshared ThreadHeap* orphanList;
private shared size_t orphanCount;
private __gshared SpinLock orphanLock = SpinLock(SpinLock.Contention.brief);

/// The registered collector (for the C region API).
private __gshared ThreadGC tgcInstance;

private shared int disableDepth;

private shared size_t statCollections;
private shared long statTotalTicks; // nanoseconds
private shared long statMaxTicks;   // nanoseconds

private void registerPool(ThreadHeap* heap, Pool* pool) nothrow @nogc
{
    pool.heap = heap;
    heap.structLock.lock();
    heap.index.insert(pool);
    heap.structLock.unlock();
    heap.poolPages += pool.npages;
    globalLock.lock();
    globalIndex.insert(pool);
    globalLock.unlock();
}

private void unregisterPool(ThreadHeap* heap, Pool* pool) nothrow @nogc
{
    heap.structLock.lock();
    heap.index.remove(pool);
    heap.poolPages -= pool.npages;
    globalLock.lock();
    globalIndex.remove(pool);
    globalLock.unlock();
    pool.destroy();
    heap.structLock.unlock();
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

    tgcInstance = emplace(gc);
    return tgcInstance;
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
private void[] setupMetadata(void[] block, uint bits, size_t padding, size_t used, size_t alignment, const TypeInfo ti) nothrow
{
    import core.internal.gc.blockmeta : __arrayStart;

    BlkInfo info;
    info.base = block.ptr;
    info.size = block.length;
    info.attr = bits;
    setBlockMeta(info, ti, alignment);
    if (bits & BlkAttr.APPENDABLE)
    {
        const tiSize = (bits & BlkAttr.STRUCTFINAL) ? (void*).sizeof : 0;
        setArrayUsed(info, used, false, size_t.max, tiSize);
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

// ---------------------------------------------------------------------------
// Shared regions
// ---------------------------------------------------------------------------

/// Spin lock that the holding thread may re-acquire (a region's finalizer
/// may free region blocks while the sweep holds the lock).
private struct OwnerLock
{
    shared size_t owner;
    size_t depth;

    pragma(inline, true)
    static size_t self() nothrow @nogc
    {
        return cast(size_t) &tlsHeap; // distinct per thread
    }

    bool heldByMe() const nothrow @nogc
    {
        return atomicLoad(owner) == self();
    }

    void lock() nothrow @nogc
    {
        const me = self();
        if (atomicLoad(owner) == me)
        {
            depth++;
            return;
        }
        while (!cas(&owner, cast(size_t) 0, me))
            spinPause();
        depth = 1;
    }

    void unlock() nothrow @nogc
    {
        if (--depth == 0)
            atomicStore(owner, cast(size_t) 0);
    }
}

private struct RegionMember
{
    ThreadBase thread;
    ThreadHeap* heap;
}

/**
 * A partitioned shared region: a heap shared by an explicit set of member
 * threads. All fields are guarded by `lock`.
 */
private struct Region
{
    uint id;
    ThreadHeap* heap;
    OwnerLock lock;
    OsVec!RegionMember members;
    OsVec!ThreadBase parked;   /// scratch: members parked by a collection
    long lastPauseNs;
    long maxPauseNs;

    static Region* create(uint id) nothrow @nogc
    {
        auto r = cast(Region*) osAlloc(roundUpPages(Region.sizeof));
        r.id = id;
        r.heap = ThreadHeap.create();
        r.heap.region = r;
        return r;
    }

    bool isMember(const ThreadHeap* h) const nothrow @nogc
    {
        foreach (i; 0 .. members.len)
            if (members.ptr[i].heap is h)
                return true;
        return false;
    }

    /// Add the calling thread. Returns false for an unattached thread.
    bool addMember(ThreadHeap* h) nothrow @nogc
    {
        auto t = ThreadBase.getThis();
        if (t is null)
            return false;
        lock.lock();
        const already = isMember(h);
        if (!already)
            members.push(RegionMember(t, h));
        lock.unlock();
        if (!already)
            h.regions.push(&this);
        return true;
    }

    /// Remove heap `h` (the caller updates `h.regions`).
    bool removeMember(ThreadHeap* h) nothrow @nogc
    {
        lock.lock();
        scope (exit) lock.unlock();
        foreach (i; 0 .. members.len)
            if (members.ptr[i].heap is h)
            {
                members.ptr[i] = members.ptr[members.len - 1];
                members.len--;
                return true;
            }
        return false;
    }
}

/// Region table, indexed by `id - 1`. Regions live for the whole process.
private __gshared OsVec!(Region*) regionTable;
private __gshared SpinLock regionsLock = SpinLock(SpinLock.Contention.brief);
/// Serializes region collections (each one parks a set of threads).
private __gshared SpinLock regionCollectLock = SpinLock(SpinLock.Contention.lengthy);

private Region* findRegion(uint id) nothrow @nogc
{
    regionsLock.lock();
    scope (exit) regionsLock.unlock();
    if (id == 0 || id > regionTable.len)
        return null;
    return regionTable.ptr[id - 1];
}

private void leaveRegion(ThreadHeap* h, Region* r) nothrow @nogc
{
    r.removeMember(h);
    foreach (i; 0 .. h.regions.len)
        if (h.regions.ptr[i] is r)
        {
            h.regions.removeAt(i);
            break;
        }
    if (h.redirect is r)
        h.redirect = null;
}

/// druntime's thread-list lock (`ThreadBase.slock`).
private auto threadListLock() nothrow @nogc
{
    return __traits(getMember, ThreadBase, "slock");
}

/// Whether `t` is still on druntime's thread list (caller holds the lock).
private bool threadListed(ThreadBase t) nothrow @nogc
{
    for (ThreadBase x = __traits(getMember, ThreadBase, "sm_tbeg"); x !is null; x = x.tupleof[tbField!"next"])
        if (x is t)
            return true;
    return false;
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
        auto heap = currentHeap();
        collectHeap(heap);
        // Also collect the regions this thread belongs to (this parks their
        // other members, never anyone else).
        for (size_t i = 0; i < heap.regions.len; i++)
            collectRegion(heap.regions.ptr[i]);
    }

    void minimize() nothrow
    {
        auto heap = currentHeap();
        if (heap.collecting || heap.inFinalizer)
            return;
        releaseEmptyPools(heap, 1);
        foreach (i; 0 .. heap.regions.len)
        {
            auto r = heap.regions.ptr[i];
            r.lock.lock();
            if (!r.heap.collecting && !r.heap.inFinalizer)
                releaseEmptyPools(r.heap, 1);
            r.lock.unlock();
        }
    }

    /// Unmap pools with no live blocks, keeping `spare` of them for reuse.
    static void releaseEmptyPools(ThreadHeap* heap, size_t spare) nothrow @nogc
    {
        size_t kept = 0;
        for (size_t i = 0; i < heap.index.pools.len;)
        {
            auto pool = heap.index.pools.ptr[i];
            if (pool.freePages == pool.npages && (pool.dedicated || kept++ >= spare))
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
        if (!size)
            return null;
        auto heap = currentHeap();
        return allocObject(heap, heap.redirect, size, bits, ti, false);
    }

    BlkInfo qalloc(size_t size, uint bits, const scope TypeInfo ti) nothrow
    {
        BlkInfo r;
        if (!size)
            return r;
        auto heap = currentHeap();
        size_t bsz = void;
        if (auto rg = heap.redirect)
            r.base = regionAllocBlock(rg, size, bits, bsz);
        else
            r.base = allocBlock(heap, size, bits, bsz);
        if (!(bits & BlkAttr.NO_SCAN))
            memset(r.base + size, 0, bsz - size);
        r.size = bsz;
        r.attr = bits;
        return r;
    }

    void* calloc(size_t size, uint bits, const TypeInfo ti) nothrow
    {
        if (!size)
            return null;
        auto heap = currentHeap();
        return allocObject(heap, heap.redirect, size, bits, ti, true);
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

        Blk b;
        if (lookupLocal(p, b))
        {
            if (b.base !is p)
                return null;
            if (resizeInPlace(heap, b, p, size, bits))
                return p;
            auto np = malloc(size, bits, ti);
            memcpy(np, p, size < b.size ? size : b.size);
            freeLocal(heap, b);
            return np;
        }

        if (auto r = lockRegionOf(p, b))
        {
            // Region block: resized under the region lock; a new block stays
            // in the same region.
            if (b.base !is p)
            {
                r.lock.unlock();
                return null;
            }
            if (resizeInPlace(r.heap, b, p, size, bits))
            {
                r.lock.unlock();
                return p;
            }
            const osz = b.size;
            r.lock.unlock();
            auto np = allocObject(heap, r, size, bits, ti, false);
            memcpy(np, p, size < osz ? size : osz);
            if (lockRegionOf(p, b) is r)
            {
                if (b.base is p && !r.heap.inFinalizer)
                    freeLocal(r.heap, b);
                r.lock.unlock();
            }
            return np;
        }

        // Foreign private block: copy into this heap; the owner reclaims the old one.
        enum uint strip = BlkAttr.APPENDABLE | BlkAttr.FINALIZE | BlkAttr.STRUCTFINAL;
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

    size_t extend(void* p, size_t minsize, size_t maxsize, const TypeInfo ti) nothrow
    {
        if (!p)
            return 0;
        Blk b;
        if (lookupLocal(p, b))
            return b.base is p ? extendIn(currentHeap(), b, p, minsize, maxsize) : 0;
        if (auto r = lockRegionOf(p, b))
        {
            const n = b.base is p ? extendIn(r.heap, b, p, minsize, maxsize) : 0;
            r.lock.unlock();
            return n;
        }
        return 0;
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
        if (heap !is null && heap.inFinalizer)
            return;
        Blk b;
        if (heap !is null && lookupLocal(p, b))
        {
            if (b.base is p) // interior pointer: no action (druntime contract)
                freeLocal(heap, b);
            return;
        }
        if (auto r = lockRegionOf(p, b))
        {
            if (b.base is p && !r.heap.inFinalizer)
                freeLocal(r.heap, b);
            r.lock.unlock();
            return;
        }
        // Foreign or unknown block: never touch it. The owner reclaims
        // it at its next collection once it is unreachable.
        if (heap !is null)
            heap.deferredForeignFrees++;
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
        Region* r;
        if (arrayInfo(ptr, info, r) == Owner.none)
            return null;
        const used = atomic ? __arrayAllocLengthAtomic(info) : __arrayAllocLength(info);
        if (r)
            r.lock.unlock();
        return __arrayStart(info)[0 .. used];
    }

    bool expandArrayUsed(void[] slice, size_t newUsed, bool atomic = false) nothrow @trusted
    {
        import core.internal.gc.blockmeta : __arrayStart;

        if (newUsed < slice.length)
            return false;
        BlkInfo info;
        Region* r;
        const own = arrayInfo(slice.ptr, info, r);
        if (own == Owner.none || own == Owner.foreign)
            return false; // foreign private blocks are never resized by non-owners
        scope (exit)
            if (r)
                r.lock.unlock();
        auto heap = r ? r.heap : tlsHeap;

        const offset = slice.ptr - __arrayStart(info);
        newUsed += offset;
        const existingUsed = slice.length + offset;
        const tiSize = (info.attr & BlkAttr.STRUCTFINAL) ? size_t.sizeof : 0;
        if (setArrayUsed(info, newUsed, atomic, existingUsed, tiSize))
            return true;
        if (info.size < PAGESIZE)
            return false;
        // Large block: try to grow into following free pages.
        const need = newUsed - (info.size - largePad(info.base));
        const ext = extendBase(heap, info.base, need, need + (newUsed >> 1));
        if (!ext)
            return false;
        info.size = ext;
        return setArrayUsed(info, newUsed, atomic, existingUsed, tiSize);
    }

    size_t reserveArrayCapacity(void[] slice, size_t request, bool atomic = false) nothrow @trusted
    {
        import core.internal.gc.blockmeta : __arrayStart, __arrayAllocLength, __arrayAllocLengthAtomic, __arrayAllocCapacity;

        BlkInfo info;
        Region* r;
        const own = arrayInfo(slice.ptr, info, r);
        if (own == Owner.none)
            return 0;
        scope (exit)
            if (r)
                r.lock.unlock();
        const offset = slice.ptr - __arrayStart(info);
        request += offset;
        const existingUsed = slice.length + offset;
        const blockUsed = atomic ? __arrayAllocLengthAtomic(info) : __arrayAllocLength(info);
        if (existingUsed != blockUsed)
            return 0;
        auto cap = __arrayAllocCapacity(info);
        if (cap < request)
        {
            if (own == Owner.foreign || info.size < PAGESIZE)
                return 0;
            const need = request - cap;
            const ext = extendBase(r ? r.heap : tlsHeap, info.base, need, need);
            if (!ext)
                return 0;
            info.size = ext;
            cap = __arrayAllocCapacity(info);
        }
        return cap - offset;
    }

    bool shrinkArrayUsed(void[] slice, size_t existingUsed, bool atomic = false) nothrow
    {
        import core.internal.gc.blockmeta : __arrayStart;

        if (existingUsed < slice.length)
            return false;
        BlkInfo info;
        Region* r;
        const own = arrayInfo(slice.ptr, info, r);
        if (own == Owner.none || own == Owner.foreign)
            return false;
        scope (exit)
            if (r)
                r.lock.unlock();
        const offset = slice.ptr - __arrayStart(info);
        existingUsed += offset;
        const newUsed = slice.length + offset;
        const tiSize = (info.attr & BlkAttr.STRUCTFINAL) ? size_t.sizeof : 0;
        return setArrayUsed(info, newUsed, atomic, existingUsed, tiSize);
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
        // Leave every region first: region blocks stay alive as long as
        // another member (or a root) still references them.
        h.redirect = null;
        foreach (i; 0 .. h.regions.len)
            h.regions.ptr[i].removeMember(h);
        h.regions.len = 0;
        if (tlsHeap is h)
            tlsHeap = null;
        t.tlsGCData() = null;
        if (h is mainHeap)
            return;
        foreach (ref c; h.cur)
            c = BinCursor.init;
        orphanLock.lock();
        h.nextOrphan = orphanList;
        orphanList = h;
        orphanLock.unlock();
        atomicOp!"+="(orphanCount, 1);
    }

    // -- shared regions ----------------------------------------------------

    /// Allocate in region `r` (caller must be a member).
    void* regionAllocBlock(Region* r, size_t needed, uint bits, out size_t bsz) nothrow
    {
        auto rh = r.heap;
        if (!r.lock.heldByMe() && rh.allocSinceCollect >= rh.threshold && atomicLoad(disableDepth) <= 0)
            collectRegion(r);
        r.lock.lock();
        if (rh.inFinalizer)
        {
            r.lock.unlock();
            onInvalidMemoryOperationError();
        }
        auto p = allocBlock(rh, needed, bits, bsz);
        r.lock.unlock();
        return p;
    }

    /// Collect region `r`: suspend its members only, mark from their roots
    /// and private heaps, resume them, then sweep the region.
    void collectRegion(Region* r) nothrow
    {
        if (r.lock.heldByMe())
            return; // called from one of this region's finalizers
        auto self = ThreadBase.getThis();
        const t0 = MonoTime.currTime;

        regionCollectLock.lock();
        r.lock.lock();
        auto rh = r.heap;
        rh.collecting = true;
        foreach (ref c; rh.cur)
            c = BinCursor.init;
        foreach (ref l; rh.partial)
            l.len = 0;
        foreach (pi; 0 .. rh.index.pools.len)
            rh.index.pools.ptr[pi].clearMarks();

        // Lock barriers, taken before anyone is suspended so that no member
        // is parked while holding a lock this collection needs: the thread
        // list, global roots, the orphan list, and every member's pool index.
        auto slock = threadListLock();
        slock.lock_nothrow();
        rootsLock.rlock();
        orphanLock.lock();

        r.parked.len = 0;
        bool selfMember = false;
        foreach (i; 0 .. r.members.len)
        {
            auto m = r.members.ptr[i];
            if (m.thread is self)
            {
                selfMember = true;
                continue;
            }
            if (!threadListed(m.thread) || !m.thread.isRunning)
                continue;
            r.parked.push(m.thread);
        }
        foreach (i; 0 .. r.members.len)
            if (r.members.ptr[i].thread !is self)
                r.members.ptr[i].heap.structLock.lock();

        const tPark = MonoTime.currTime;
        size_t signalled = 0;
        foreach (i; 0 .. r.parked.len)
        {
            if (druntimeSuspend(cast(Thread) cast(void*) r.parked.ptr[i]))
                signalled++;
            else
                r.parked.ptr[i] = null; // exited meanwhile
        }
        static if (suspendIsAsync)
        {
            for (; signalled; --signalled)
                while (sem_wait(&druntimeSuspendCount) != 0)
                    if (errno != EINTR)
                        break;
        }
        foreach (i; 0 .. r.members.len)
            if (r.members.ptr[i].thread !is self)
                r.members.ptr[i].heap.structLock.unlock();

        // Mark. Region blocks are traced; private blocks are not traced
        // but every member's (and orphan's) allocated blocks are scanned.
        if (selfMember)
        {
            callWithStackShell((void* sp) nothrow {
                auto ctx = self.tupleof[tbField!"m_curr"];
                if (ctx !is null)
                {
                    scanRange(rh, sp, ctx.bstack);
                    for (auto w = ctx.within; w !is null; w = w.within)
                        if (w.tstack && w.bstack)
                            scanRange(rh, w.tstack, w.bstack);
                }
                drain(rh);
            });
            if (auto tlsData = self.tupleof[tbField!"m_tlsrtdata"])
                rt_tlsgc_scan(tlsData, (void* b, void* e) nothrow { scanRange(rh, b, e); });
            if (auto own = tlsHeap)
                scanHeapContents(own, rh);
        }
        foreach (i; 0 .. r.parked.len)
            if (auto t = r.parked.ptr[i])
                scanParkedThread(t, rh);
        foreach (i; 0 .. r.members.len)
            if (r.members.ptr[i].thread !is self)
                scanHeapContents(r.members.ptr[i].heap, rh);
        for (auto o = orphanList; o !is null; o = o.nextOrphan)
            scanHeapContents(o, rh);
        scanSuspendedFibersInto(rh);
        foreach (ref rt; roots)
            markCandidate(rh, rt.proot);
        foreach (ref rg; ranges)
            scanRange(rh, rg.pbot, rg.ptop);
        drain(rh);

        foreach (i; 0 .. r.parked.len)
            if (auto t = r.parked.ptr[i])
                druntimeResume(t);
        const pauseNs = (MonoTime.currTime - tPark).total!"nsecs";

        orphanLock.unlock();
        rootsLock.runlock();
        slock.unlock_nothrow();
        regionCollectLock.unlock();

        // Sweep with members running again. The region lock stays held, so
        // nothing allocates into the region until the sweep is done.
        // Finalizers run on this thread; they must not be redirected into
        // the region being swept.
        auto own = tlsHeap;
        Region* savedRedirect = own ? own.redirect : null;
        if (own)
            own.redirect = null;
        sweep(rh);
        if (own)
            own.redirect = savedRedirect;

        rh.numCollections++;
        rh.allocSinceCollect = 0;
        rh.threshold = rh.usedBytes > minCollectThreshold ? rh.usedBytes : minCollectThreshold;
        rh.collecting = false;
        r.lastPauseNs = pauseNs;
        if (pauseNs > r.maxPauseNs)
            r.maxPauseNs = pauseNs;
        r.lock.unlock();

        recordCollection((MonoTime.currTime - t0).total!"nsecs");
    }

    /// Registers, stacks (current context chain) and TLS of a parked thread.
    static void scanParkedThread(ThreadBase t, ThreadHeap* dst) nothrow
    {
        for (auto c = t.tupleof[tbField!"m_curr"]; c !is null; c = c.within)
            if (c.tstack && c.bstack)
                scanRange(dst, c.tstack, c.bstack);
        if (auto regs = t.savedRegisters())
            scanRange(dst, regs.ptr, regs.ptr + regs.length);
        if (auto tlsData = t.tupleof[tbField!"m_tlsrtdata"])
            rt_tlsgc_scan(tlsData, (void* b, void* e) nothrow { scanRange(dst, b, e); });
        drain(dst);
    }

    /// Scan every allocated, scannable block of `src` for pointers into
    /// `dst` (conservatively: `src` is not traced from roots).
    static void scanHeapContents(ThreadHeap* src, ThreadHeap* dst) nothrow @nogc
    {
        foreach (pi; 0 .. src.index.pools.len)
        {
            auto pool = src.index.pools.ptr[pi];
            size_t pg = 0;
            while (pg < pool.npages)
            {
                const k = pool.kind[pg];
                if (k < NBINS)
                {
                    const sh = binShift[k];
                    const step = (cast(size_t) 1 << sh) >> GRAN_SHIFT;
                    const per = PAGESIZE >> sh;
                    auto pbase = pool.base + pg * PAGESIZE;
                    const g0 = pg * GRANS_PER_PAGE;
                    foreach (i; 0 .. per)
                    {
                        const a = pool.attr[g0 + i * step];
                        if ((a & A_ALLOC) && !(a & BlkAttr.NO_SCAN))
                        {
                            auto blk = pbase + (i << sh);
                            scanRange(dst, blk, blk + (cast(size_t) 1 << sh));
                        }
                    }
                    pg++;
                }
                else if (k == PG_LARGE)
                {
                    size_t n = pool.info[pg];
                    if (n == 0 || pg + n > pool.npages)
                        n = 1; // head being set up by its (parked) owner
                    const a = pool.attr[pg * GRANS_PER_PAGE];
                    if ((a & A_ALLOC) && !(a & BlkAttr.NO_SCAN))
                    {
                        auto blk = pool.base + pg * PAGESIZE;
                        scanRange(dst, blk, blk + n * PAGESIZE);
                    }
                    pg += n;
                }
                else
                    pg++;
            }
            drain(dst);
        }
    }

    /// Returns the region owning `p` with its lock held and `b` describing
    /// the block (`b.base` may differ from `p` for interior pointers), or
    /// null when `p` is not in a live region block.
    static Region* lockRegionOf(void* p, out Blk b) nothrow @nogc
    {
        Region* r;
        globalLock.lock();
        if (auto pool = globalIndex.find(p))
            r = (cast(ThreadHeap*) pool.heap).region;
        globalLock.unlock();
        if (r is null)
            return null;
        r.lock.lock();
        // Re-resolve under the region lock: the pool set may have changed.
        auto pool = r.heap.index.find(p);
        if (pool !is null)
        {
            b.pool = pool;
            if (pool.locate(p, b.base, b.size, b.gran, b.page))
                return r;
        }
        r.lock.unlock();
        return null;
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

    enum Owner { none, local, region, foreign }

    /// Block info for an APPENDABLE block (base pointer may be interior).
    /// For a region block, returns with that region's lock held in `r`.
    static Owner arrayInfo(void* p, out BlkInfo info, out Region* r) nothrow
    {
        Blk b;
        if (!p)
            return Owner.none;
        Owner own;
        if (lookupLocal(p, b))
            own = Owner.local;
        else if ((r = lockRegionOf(p, b)) !is null)
            own = Owner.region;
        else
        {
            globalLock.lock();
            const ok = lookupGlobal(p, b);
            const a = ok ? b.attr : 0;
            globalLock.unlock();
            if (!ok || !(a & BlkAttr.APPENDABLE))
                return Owner.none;
            info.base = b.base;
            info.size = b.size;
            info.attr = a & A_MASK;
            return Owner.foreign;
        }
        const a = b.attr;
        if (!(a & BlkAttr.APPENDABLE))
        {
            if (r)
            {
                r.lock.unlock();
                r = null;
            }
            return Owner.none;
        }
        info.base = b.base;
        info.size = b.size;
        info.attr = a & A_MASK;
        return own;
    }

    // -- allocation --------------------------------------------------------

    /// malloc/calloc body: metadata, padding and zeroing around a block
    /// from `heap` (or from region `r` when non-null).
    pragma(inline, true)
    void* allocObject(ThreadHeap* heap, Region* r, size_t size, uint bits, const TypeInfo ti, bool zeroAll) nothrow
    {
        adjustAttrs(bits, ti);
        const alignment = blockAlignment(bits);
        const padding = allocPad(size, alignment, bits);
        bool overflow;
        const needed = addu(size, padding, overflow);
        if (overflow)
            return null;
        size_t bsz = void;
        auto p = r ? regionAllocBlock(r, needed, bits, bsz) : allocBlock(heap, needed, bits, bsz);
        auto ret = setupMetadata(p[0 .. bsz], bits, padding, size, alignment, ti);
        if (zeroAll)
            memset(ret.ptr, 0, (bits & BlkAttr.NO_SCAN) ? size : ret.length);
        else if (!(bits & BlkAttr.NO_SCAN))
            memset(ret.ptr + size, 0, ret.length - size);
        return ret.ptr;
    }

    /// Shrink or grow block `b` (base `p`) of `heap` in place. On success
    /// the attribute byte is updated from `bits` (defaulted from the block).
    bool resizeInPlace(ThreadHeap* heap, ref Blk b, void* p, size_t size, ref uint bits) nothrow
    {
        enum uint strip = BlkAttr.APPENDABLE | BlkAttr.FINALIZE | BlkAttr.STRUCTFINAL;
        if (!bits)
            bits = b.attr & A_MASK & ~strip;
        if (b.size <= MAX_SMALL)
        {
            if (size <= b.size && size > b.size / 2)
            {
                b.pool.attr[b.gran] = cast(ubyte)(A_ALLOC | (bits & A_MASK));
                if (!(bits & BlkAttr.NO_SCAN))
                    memset(p + size, 0, b.size - size);
                return true;
            }
            return false;
        }
        if (size <= MAX_SMALL)
            return false;
        const want = roundUpPages(size) / PAGESIZE;
        const have = b.size / PAGESIZE;
        auto pool = b.pool;
        const pg = b.page;
        if (want <= have)
        {
            if (pool.dedicated && want != have)
                return false; // a dedicated pool holds exactly one block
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
            return true;
        }
        if (growInPlace(heap, pool, pg, have, want - have))
        {
            pool.attr[b.gran] = cast(ubyte)(A_ALLOC | (bits & A_MASK));
            if (!(bits & BlkAttr.NO_SCAN))
                memset(p + b.size, 0, want * PAGESIZE - b.size);
            return true;
        }
        return false;
    }

    /// `GC.extend` on a large block `b` (base `p`) of `heap`.
    size_t extendIn(ThreadHeap* heap, ref Blk b, void* p, size_t minsize, size_t maxsize) nothrow
    {
        if (b.size <= MAX_SMALL)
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

    size_t extendBase(ThreadHeap* heap, void* base, size_t minsize, size_t maxsize) nothrow
    {
        if (heap is null)
            return 0;
        auto pool = heap.index.find(base);
        if (pool is null)
            return 0;
        Blk b;
        b.pool = pool;
        if (!pool.locate(base, b.base, b.size, b.gran, b.page) || b.base !is base)
            return 0;
        return extendIn(heap, b, base, minsize, maxsize);
    }

    void* allocBlock(ThreadHeap* heap, size_t needed, uint bits, out size_t bsz) nothrow
    {
        if (heap.inFinalizer)
            onInvalidMemoryOperationError();
        static if (__traits(hasMember, BlkAttr, "ALIGNMENT_MASK"))
        {
            if (bits & BlkAttr.ALIGNMENT_MASK)
            {
                const al = blockAlignment(bits);
                if (al > PAGESIZE)
                    return allocLarge(heap, needed, bits, bsz, al);
                // Small slots are naturally aligned to their size class and
                // large blocks to a page.
                if (needed < al)
                    needed = al;
            }
        }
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
        return allocLarge(heap, needed, bits, bsz, PAGESIZE);
    }

    void maybeCollect(ThreadHeap* heap) nothrow
    {
        if (heap.region !is null)
            return; // region heaps collect in regionAllocBlock, outside the lock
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
    PageRef takePages(ThreadHeap* heap, size_t n, size_t alignment = PAGESIZE) nothrow
    {
        if (alignment > PAGESIZE)
        {
            // Over-aligned block: a dedicated pool with room to slide the
            // head page up to the requested alignment.
            const slack = alignment / PAGESIZE;
            auto pool = Pool.create(n + slack, true);
            const addr = cast(size_t) pool.base;
            const aligned = (addr + alignment - 1) & ~(alignment - 1);
            const pg = (aligned - addr) / PAGESIZE;
            pool.headPage = pg;
            registerPool(heap, pool);
            pool.freePages -= n;
            return PageRef(pool, pg);
        }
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

    void* allocLarge(ThreadHeap* heap, size_t needed, uint bits, out size_t bsz, size_t alignment) nothrow
    {
        if (needed > size_t.max / 2)
            onOutOfMemoryError();
        maybeCollect(heap);
        const n = roundUpPages(needed) / PAGESIZE;
        if (n > uint.max)
            onOutOfMemoryError();
        auto r = takePages(heap, n, alignment);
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
        // orphanLock is held until the orphans are fully merged, so a region
        // collector sees each orphan either on the list or in `heap`.
        orphanLock.lock();
        auto list = orphanList;
        orphanList = null;
        globalLock.lock();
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
            heap.structLock.lock();
            foreach (pi; 0 .. o.index.pools.len)
            {
                auto pool = o.index.pools.ptr[pi];
                heap.index.insert(pool);
                heap.poolPages += pool.npages;
                // Their small pages get partial-list entries in the sweep.
            }
            heap.structLock.unlock();
            heap.usedBytes += o.usedBytes;
            o.destroyEmpty();
            atomicOp!"-="(orphanCount, 1);
        }
        orphanLock.unlock();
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

        const adopted = heap is mainHeap && atomicLoad(orphanCount);
        if (adopted)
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
        // Adopted heaps of exited threads would otherwise leave their empty
        // pools behind on every thread exit. (Not on every collection: that
        // would unmap and remap pools in a tight allocate/collect loop.)
        if (adopted)
            releaseEmptyPools(heap, 2);

        heap.numCollections++;
        heap.allocSinceCollect = 0;
        heap.threshold = heap.usedBytes > minCollectThreshold ? heap.usedBytes : minCollectThreshold;
        heap.collecting = false;

        recordCollection((MonoTime.currTime - t0).total!"nsecs");
    }

    static void recordCollection(long ticks) nothrow @nogc
    {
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
            markThreadObjects(heap);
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
        else
            static assert(false, "druntime thread internals changed; update tgc fiber scanning");
    }

    /// Mark the druntime `Thread` objects themselves (listed and about to
    /// start). The thread list is intrusive, so a thread object reachable
    /// only through another heap's thread object would otherwise be freed
    /// while its thread runs (`std.concurrency.spawn` keeps no reference).
    /// Caller holds the thread-list lock.
    static void markThreadObjects(ThreadHeap* heap) nothrow @nogc
    {
        for (ThreadBase t = __traits(getMember, ThreadBase, "sm_tbeg"); t !is null;
            t = t.tupleof[tbField!"next"])
            markCandidate(heap, cast(void*) t);
        auto starting = __traits(getMember, ThreadBase, "pAboutToStart");
        foreach (i; 0 .. __traits(getMember, ThreadBase, "nAboutToStart"))
            markCandidate(heap, cast(void*) starting[i]);
    }

    /// Like scanSuspendedFibers, for a caller that already holds the
    /// thread-list lock and has parked the members it scanned.
    static void scanSuspendedFibersInto(ThreadHeap* heap) nothrow
    {
        markThreadObjects(heap);
        static bool running(StackContext* c) nothrow @nogc
        {
            for (ThreadBase t = __traits(getMember, ThreadBase, "sm_tbeg"); t !is null;
                t = t.tupleof[tbField!"next"])
                for (auto w = t.tupleof[tbField!"m_curr"]; w !is null; w = w.within)
                    if (w is c)
                        return true;
            return false;
        }

        for (StackContext* c = __traits(getMember, ThreadBase, "sm_cbeg"); c !is null; c = c.next)
        {
            if (c.tstack is null || c.bstack is null || c.tstack is c.bstack)
                continue;
            if (running(c))
                continue;
            scanRange(heap, c.tstack, c.bstack);
        }
        drain(heap);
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
            if (pool.dedicated && !(pool.attr[pool.headPage * GRANS_PER_PAGE] & A_ALLOC))
            {
                unregisterPool(heap, pool);
                continue; // same index now holds the next pool
            }
            pi++;
        }
    }
}

// ---------------------------------------------------------------------------
// Region C API (names match the dlang-supplemental druntime `feature/tgc`
// branch). The D wrapper is `tgc.region`.
// ---------------------------------------------------------------------------

/// Version string of this collector.
extern (C) const(char)* _d_tgc_version() nothrow @nogc
{
    return "0.2.0";
}

/// Create a partitioned shared region; returns its id (never 0).
extern (C) uint _d_tgc_region_create() nothrow @nogc
{
    regionsLock.lock();
    const id = cast(uint)(regionTable.len + 1);
    auto r = Region.create(id);
    regionTable.push(r);
    regionsLock.unlock();
    return id;
}

/// Make the calling thread a member of `regionId`.
extern (C) bool _d_tgc_region_attach(uint regionId) nothrow @nogc
{
    auto r = findRegion(regionId);
    return r !is null && r.addMember(currentHeap());
}

/// Remove the calling thread from `regionId`. Any region pointers it still
/// holds no longer keep their blocks alive.
extern (C) bool _d_tgc_region_detach(uint regionId) nothrow @nogc
{
    auto r = findRegion(regionId);
    auto h = tlsHeap;
    if (r is null || h is null || !r.isMember(h))
        return false;
    leaveRegion(h, r);
    return true;
}

/// Whether the calling thread is a member of `regionId`.
extern (C) bool _d_tgc_region_is_attached(uint regionId) nothrow @nogc
{
    auto r = findRegion(regionId);
    auto h = tlsHeap;
    if (r is null || h is null)
        return false;
    r.lock.lock();
    const m = r.isMember(h);
    r.lock.unlock();
    return m;
}

/// Collect `regionId`, parking only its member threads.
extern (C) bool _d_tgc_region_collect(uint regionId) nothrow
{
    auto r = findRegion(regionId);
    if (r is null || tgcInstance is null)
        return false;
    tgcInstance.collectRegion(r);
    return true;
}

/// Allocate `size` bytes in `regionId` (calling thread must be a member;
/// returns null otherwise). Same `bits` as `GC.malloc`; no finalizer.
extern (C) void* _d_tgc_region_malloc(uint regionId, size_t size, uint bits) nothrow
{
    auto r = findRegion(regionId);
    auto h = currentHeap();
    if (r is null || !size || tgcInstance is null)
        return null;
    r.lock.lock();
    const member = r.isMember(h);
    r.lock.unlock();
    if (!member)
        return null;
    return tgcInstance.allocObject(h, r, size, bits, null, false);
}

/// Route every GC allocation of the calling thread into `regionId`
/// (joining it if needed) until `_d_tgc_region_leave`. Returns the
/// previous target (0 = private heap), or uint.max on failure.
extern (C) uint _d_tgc_region_enter(uint regionId) nothrow @nogc
{
    auto h = currentHeap();
    const prev = h.redirect ? h.redirect.id : 0;
    if (regionId == 0)
    {
        h.redirect = null;
        return prev;
    }
    auto r = findRegion(regionId);
    if (r is null || !r.addMember(h))
        return uint.max;
    h.redirect = r;
    return prev;
}

/// Restore the allocation target returned by `_d_tgc_region_enter`.
extern (C) void _d_tgc_region_leave(uint previousId) nothrow @nogc
{
    auto h = currentHeap();
    if (previousId == 0)
    {
        h.redirect = null;
        return;
    }
    auto r = findRegion(previousId);
    h.redirect = (r !is null && r.isMember(h)) ? r : null;
}

/// Id of the region owning `p` (0 when `p` is not in a region block).
extern (C) uint _d_tgc_region_of(const void* p) nothrow @nogc
{
    if (p is null || globalIndexStorage is null)
        return 0;
    globalLock.lock();
    scope (exit) globalLock.unlock();
    if (auto pool = globalIndex.find(p))
        if (auto r = (cast(ThreadHeap*) pool.heap).region)
            return r.id;
    return 0;
}

/// Region statistics (see `tgc.region.RegionStats`).
struct TgcRegionStats
{
    size_t usedBytes;
    size_t mappedBytes;
    size_t members;
    size_t collections;
    long lastPauseNs;
    long maxPauseNs;
}

extern (C) bool _d_tgc_region_stats(uint regionId, TgcRegionStats* out_) nothrow @nogc
{
    auto r = findRegion(regionId);
    if (r is null || out_ is null)
        return false;
    r.lock.lock();
    out_.usedBytes = r.heap.usedBytes;
    out_.mappedBytes = r.heap.poolPages * PAGESIZE;
    out_.members = r.members.len;
    out_.collections = r.heap.numCollections;
    out_.lastPauseNs = r.lastPauseNs;
    out_.maxPauseNs = r.maxPauseNs;
    r.lock.unlock();
    return true;
}
