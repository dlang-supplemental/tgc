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
import core.time : MonoTime, Duration, dur, convClockFreq;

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

version (Windows)
{
    // Windows uses a dedicated non-throwing suspend/context-capture path below
    // instead of druntime's `core.thread.osthread.suspend`/`resume` (which
    // throw `ThreadError` on transient `GetThreadContext` `ERROR_GEN_FAILURE`
    // without resuming the thread, unwinding past `nothrow` lock cleanups).
    import core.sys.windows.basetsd : HANDLE;
    import core.sys.windows.winbase : GetModuleHandleA, GetProcAddress,
        GetThreadContext, ResumeThread, SuspendThread, SwitchToThread;
    import core.sys.windows.winnt : CONTEXT, CONTEXT_CONTROL, CONTEXT_INTEGER;
}
else
{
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
}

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
        if (a <= BlkAttr.ALIGNMENT_16 || a > BlkAttr.ALIGNMENT_MAX)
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
    {
        // `allocBlock` routes `alignment > MAX_SMALL` to large (>= PAGESIZE)
        // blocks, where `blockmeta` always uses `LargeArrayHeader` (`LARGEPAD`).
        if ((bits & BlkAttr.APPENDABLE) && alignment > MAX_SMALL)
            return bm.LARGEPAD(alignment);
        return bm.__allocPad(size, alignment, bits);
    }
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

static assert(tbField!"m_curr" >= 0 && tbField!"m_tlsrtdata" >= 0
    && tbField!"m_main" >= 0 && tbField!"m_lock" >= 0,
    "druntime ThreadBase layout changed; update tgc stack/TLS scanning");
static assert(ThreadBase.tupleof[tbField!"m_main"].offsetof > 0,
    "ThreadBase.m_main must sit at a non-zero class offset");

version (Windows)
{
    /// Index of a (possibly private) `Thread` field, for read-only handle access.
    private enum threadField(string name) = () {
        int r = -1;
        static foreach (i; 0 .. Thread.tupleof.length)
            static if (__traits(identifier, Thread.tupleof[i]) == name)
                r = i;
        return r;
    }();

    private struct WinThreadBasicInfo
    {
        int ExitStatus;
        void** TebBaseAddress;
        void* ProcessId;
        void* ThreadId;
        size_t AffinityMask;
        int Priority;
        int BasePriority;
    }

    private alias WinNtQueryInfoThreadFn = extern (Windows) int function(
        HANDLE, uint, void*, uint, uint*) nothrow @nogc;

    /// Pre-resolved `NtQueryInformationThread` pointer (never resolved via
    /// `GetModuleHandleA`/`GetProcAddress` while another thread is suspended,
    /// which could deadlock on the Windows loader lock).
    private __gshared WinNtQueryInfoThreadFn winNtQueryInfoThread;

    private void initWinSuspendSupport() nothrow @nogc
    {
        if (atomicLoad!(MemoryOrder.acq)(*cast(shared(WinNtQueryInfoThreadFn)*) &winNtQueryInfoThread) !is null)
            return;
        if (auto nthnd = GetModuleHandleA("NTDLL"))
        {
            auto fn = cast(WinNtQueryInfoThreadFn) GetProcAddress(nthnd, "NtQueryInformationThread");
            if (fn !is null)
                atomicStore!(MemoryOrder.rel)(*cast(shared(WinNtQueryInfoThreadFn)*) &winNtQueryInfoThread, fn);
        }
    }

    private HANDLE threadWinHandle(ThreadBase tb) nothrow @nogc
    {
        static if (tbField!"m_tdescr" >= 0)
            return tb.tupleof[tbField!"m_tdescr"].hndl;
        else static if (threadField!"m_hndl" >= 0)
            return (cast(Thread) cast(void*) tb).tupleof[threadField!"m_hndl"];
        else
            static assert(false, "druntime Windows Thread handle layout changed; update tgc");
    }

    /// Captured registers and stack bounds for one parked Windows member.
    /// Kept in `Region.parkedWin` so `tgc` never mutates druntime `Thread`
    /// fields (`m_reg`, `m_curr.tstack`, `m_curr.bstack`).
    private struct WinParkedContext
    {
        ThreadBase thread;
        HANDLE hndl;
        void* tstack;
        void* bstack;
        bool hasActiveStack;
        version (X86)
            uint[8] regs;
        else version (X86_64)
            ulong[16] regs;
        else version (AArch64)
            ulong[33] regs;
        else
            static assert(false, "Architecture not supported.");
    }

    private enum WinSuspendResult : ubyte
    {
        suspended,   /// Thread is suspended and registers/stack were captured.
        exited,      /// Thread is no longer running (not left suspended).
        retryNeeded, /// Transient capture failure; thread was resumed if suspended.
    }

    /// Inline `SwitchToThread` retries for transient Windows `GetThreadContext`
    /// failures (`ERROR_GEN_FAILURE` while the target is in `ZwCreateThreadEx`).
    private enum uint winCtxMaxTries = 16;
    /// Full backout-and-retry attempts (outside all locks) if inline retries fail.
    private enum uint winParkMaxRetries = 32;

    private void winResumeOne(HANDLE hndl) nothrow @nogc
    {
        if (hndl !is null && hndl != cast(HANDLE) -1)
            ResumeThread(hndl);
    }

    /// Non-throwing Windows thread suspend + context capture. Never leaves
    /// `tb` suspended on failure (`exited` / `retryNeeded`), never throws
    /// `ThreadError`, and never calls loader-lock APIs while `tb` is paused.
    private WinSuspendResult winSuspendOne(ThreadBase tb, out WinParkedContext dst) nothrow @nogc
    {
        dst = WinParkedContext.init;
        if (tb is null || !tb.isRunning)
            return WinSuspendResult.exited;
        if (tb is ThreadBase.getThis())
            return WinSuspendResult.retryNeeded;

        auto hndl = threadWinHandle(tb);
        if (hndl is null || hndl == cast(HANDLE) -1)
            return tb.isRunning ? WinSuspendResult.retryNeeded : WinSuspendResult.exited;

        if (SuspendThread(hndl) == 0xFFFFFFFFu)
            return tb.isRunning ? WinSuspendResult.retryNeeded : WinSuspendResult.exited;

        // `SuspendThread` succeeded; every non-`suspended` exit MUST resume `hndl`.
        // Guarantee 16-byte alignment for `CONTEXT` on x64/ARM64 regardless of
        // compiler stack-frame alignment.
        ubyte[CONTEXT.sizeof + 15] ctxBuf = void;
        auto ctx = cast(CONTEXT*) ((cast(size_t) ctxBuf.ptr + 15) & ~cast(size_t) 15);

        bool gotCtx = false;
        foreach (attempt; 0 .. winCtxMaxTries)
        {
            ctx.ContextFlags = CONTEXT_INTEGER | CONTEXT_CONTROL;
            if (GetThreadContext(hndl, ctx) != 0)
            {
                gotCtx = true;
                break;
            }
            if (!tb.isRunning)
                break;
            if (attempt + 1 < winCtxMaxTries)
                SwitchToThread();
        }

        if (!gotCtx)
        {
            winResumeOne(hndl);
            return tb.isRunning ? WinSuspendResult.retryNeeded : WinSuspendResult.exited;
        }

        dst.thread = tb;
        dst.hndl = hndl;

        void* sp = null;
        version (X86)
        {
            sp = cast(void*) ctx.Esp;
            dst.regs[0] = ctx.Eax;
            dst.regs[1] = ctx.Ebx;
            dst.regs[2] = ctx.Ecx;
            dst.regs[3] = ctx.Edx;
            dst.regs[4] = ctx.Edi;
            dst.regs[5] = ctx.Esi;
            dst.regs[6] = ctx.Ebp;
            dst.regs[7] = ctx.Esp;
        }
        else version (X86_64)
        {
            sp = cast(void*) ctx.Rsp;
            dst.regs[0] = ctx.Rax;
            dst.regs[1] = ctx.Rbx;
            dst.regs[2] = ctx.Rcx;
            dst.regs[3] = ctx.Rdx;
            dst.regs[4] = ctx.Rdi;
            dst.regs[5] = ctx.Rsi;
            dst.regs[6] = ctx.Rbp;
            dst.regs[7] = ctx.Rsp;
            dst.regs[8] = ctx.R8;
            dst.regs[9] = ctx.R9;
            dst.regs[10] = ctx.R10;
            dst.regs[11] = ctx.R11;
            dst.regs[12] = ctx.R12;
            dst.regs[13] = ctx.R13;
            dst.regs[14] = ctx.R14;
            dst.regs[15] = ctx.R15;
        }
        else version (AArch64)
        {
            sp = cast(void*) ctx.Sp;
            foreach (i; 0 .. 31)
                dst.regs[i] = ctx.X[i];
            dst.regs[31] = ctx.Sp;
            dst.regs[32] = ctx.Pc;
        }
        else
            static assert(false, "Architecture not supported.");

        const locked = atomicLoad!(MemoryOrder.acq)(*cast(shared(bool)*) &tb.tupleof[tbField!"m_lock"]);
        if (!locked)
        {
            dst.hasActiveStack = true;
            dst.tstack = sp;
            void* sb = null;
            if (auto fn = atomicLoad!(MemoryOrder.acq)(*cast(shared(WinNtQueryInfoThreadFn)*) &winNtQueryInfoThread))
            {
                WinThreadBasicInfo tbi;
                if (fn(hndl, 0, &tbi, cast(uint) tbi.sizeof, null) == 0 && tbi.TebBaseAddress !is null)
                    sb = tbi.TebBaseAddress[1];
            }
            if (sb is null || (sp !is null && sb < sp))
                if (auto curr = tb.tupleof[tbField!"m_curr"])
                    sb = curr.bstack;
            dst.bstack = sb;
        }

        return WinSuspendResult.suspended;
    }
}

/// Minimum bytes allocated between automatic collections of one heap.
private enum size_t minCollectThreshold = 4 * 1024 * 1024;
/// Orphan count above which any collecting thread may adopt orphans if
/// `mainHeap` is idle and not collecting.
private enum size_t orphanOverflowThreshold = 16;
/// Minimum unpaused recovery window after a region collection parks other
/// members (spin-yielded to avoid Windows 15.6 ms Sleep(1) quantization).
private enum long regionMinCooldownNs = 200_000;        // 200 us
/// Above this remaining wait, use OS Thread.sleep instead of Thread.yield.
private enum long regionSleepThresholdNs = 1_000_000;   // 1 ms
/// Upper bound on a single post-pause recovery window (bounds delay after
/// external OS/debugger hiccups while ensuring large unpaused slices).
private enum long regionMaxCooldownNs = 200_000_000;    // 200 ms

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
    OsVec!ScanRange fiberRanges; /// scratch: heap-owned suspended fiber stacks scanned outside slock

    size_t usedBytes;        /// bytes in allocated blocks (block granularity)
    size_t poolPages;        /// pages mapped for this heap
    ulong allocatedTotal;    /// bytes handed out on this thread since start
    size_t allocSinceCollect;
    size_t threshold;
    size_t numCollections;
    size_t deferredForeignFrees;

    shared bool collecting;  /// seq/rel paired with `runFinalizersActive`
    bool inFinalizer;
    bool markOverflow;       /// mark stack failed to grow; drain falls back to full scan
    shared bool inMutator;   /// set during explicit free/resize; paired with `runFinalizersActive`
    shared bool retiring;    /// set while exiting thread removes itself from regions
    /// Monotonic tick deadline before which no region collection should
    /// re-park this thread (covers overlapping regions).
    shared long parkedUntilTicks;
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

    bool inRegion(const Region* r) const nothrow @nogc
    {
        foreach (i; 0 .. regions.len)
            if (regions.ptr[i] is r)
                return true;
        return false;
    }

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
        fiberRanges.release();
        regions.release();
        osFree(&this, roundUpPages(ThreadHeap.sizeof));
    }
}

// ---------------------------------------------------------------------------
// Global state
// ---------------------------------------------------------------------------

/// Calling thread's heap (D TLS).
private ThreadHeap* tlsHeap;
/// Nesting depth of finalizers executing on the calling thread (covers both
/// private and region finalizers, and `runFinalizers`).
private uint tlsInFinalizerDepth;

/// All pools of all heaps, for resolving pointers owned by another thread.
/// Lives in OS memory: static data is a GC root range, and the index's
/// min/max bounds are pool addresses that would otherwise pin blocks.
private __gshared PoolIndex* globalIndexStorage;

private ref PoolIndex globalIndex() nothrow @nogc
{
    return *globalIndexStorage;
}
private __gshared SpinLock globalLock = SpinLock(SpinLock.Contention.brief);

/// Active `runFinalizers` calls (non-zero only during shared-library unload or
/// `gc_term` cleanup=finalize). Defers explicit `GC.free` and keeps `slock`
/// around private fiber scanning while finalizers are executing outside locks.
private shared size_t runFinalizersActive;

private struct PendingFin
{
    void* base;
    size_t size;
    AttrWord attr;
}

/// Stack-allocated pin range for blocks claimed by `runFinalizers` whose
/// destructors execute outside all locks. Guarded by `rootsLock`.
private struct FinPinRange
{
    PendingFin* ptr;
    size_t len;
    FinPinRange* next;
}

private __gshared FinPinRange* finPinHead;

/// Preferred heap that adopts exiting threads' pools; guarded by `orphanLock`
/// on transition (cleared if that thread exits, reclaimed by the next thread).
private __gshared ThreadHeap* mainHeap;
/// Heaps of exited threads waiting to be adopted. Guarded by `orphanLock`.
private __gshared ThreadHeap* orphanList;
private shared size_t orphanCount;
private __gshared SpinLock orphanLock = SpinLock(SpinLock.Contention.brief);

/// The registered collector (for the C region API).
private __gshared ThreadGC tgcInstance;

private shared int disableDepth;

private shared size_t statCollections;
private shared long statTotalTicks;      // nanoseconds
private shared long statMaxTicks;        // nanoseconds
private shared long statTotalPauseTicks; // nanoseconds (mark/park pause only)
private shared long statMaxPauseTicks;   // nanoseconds

private void registerPool(ThreadHeap* heap, Pool* pool) nothrow @nogc
{
    pool.heap = heap;
    {
        heap.structLock.lock();
        scope (exit) heap.structLock.unlock();
        heap.index.insert(pool);
    }
    bool addedGlobal = false;
    scope (failure)
    {
        if (!addedGlobal)
        {
            heap.structLock.lock();
            scope (exit) heap.structLock.unlock();
            heap.index.remove(pool);
        }
    }
    {
        globalLock.lock();
        scope (exit) globalLock.unlock();
        globalIndex.insert(pool);
        addedGlobal = true;
    }
    heap.poolPages += pool.npages;
}

private void unregisterPool(ThreadHeap* heap, Pool* pool) nothrow @nogc
{
    heap.structLock.lock();
    scope (exit) heap.structLock.unlock();
    heap.index.remove(pool);
    heap.poolPages -= pool.npages;
    {
        globalLock.lock();
        scope (exit) globalLock.unlock();
        globalIndex.remove(pool);
    }
    pool.destroy();
}

private ThreadHeap* currentHeap() nothrow @nogc
{
    if (auto h = tlsHeap)
        return h;
    auto h = ThreadHeap.create();
    tlsHeap = h;
    if (atomicLoad!(MemoryOrder.acq)(*cast(shared(ThreadHeap*)*) &mainHeap) is null)
    {
        orphanLock.lock();
        scope (exit) orphanLock.unlock();
        if (atomicLoad!(MemoryOrder.acq)(*cast(shared(ThreadHeap*)*) &mainHeap) is null)
            atomicStore!(MemoryOrder.rel)(*cast(shared(ThreadHeap*)*) &mainHeap, cast(shared ThreadHeap*) h);
    }
    if (auto t = ThreadBase.getThis())
        atomicStore!(MemoryOrder.rel)(*cast(shared(void*)*) &t.tlsGCData(), cast(shared void*) h);
    return h;
}

// register GC in C constructor
private pragma(crt_constructor) void gc_tgc_ctor()
{
    version (Windows)
        initWinSuspendSupport();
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
        atomicStore!(MemoryOrder.rel)(*cast(shared(void*)*) &base.tlsGCData(), cast(shared void*) tlsHeap);
}

private shared bool tgcInitialized;

/// True once the runtime has selected and constructed `tgc` as the active GC.
extern (C) bool tgc_isActive() nothrow @nogc
{
    return atomicLoad!(MemoryOrder.acq)(tgcInitialized);
}

private GC initialize()
{
    import core.lifetime : emplace;

    auto gc = cast(ThreadGC) cstdlib.malloc(__traits(classInstanceSize, ThreadGC));
    if (!gc)
        onOutOfMemoryError();

    tgcInstance = emplace(gc);
    // Publish `tgcInstance` before `tgcInitialized` with release semantics
    // so ARM64 readers observing `tgc_isActive() == true` see `tgcInstance`.
    atomicStore!(MemoryOrder.rel)(tgcInitialized, true);
    return tgcInstance;
}

private bool isStructTypeInfo(const TypeInfo ti) nothrow @nogc
{
    auto ci = typeid(ti);
    if (ci is typeid(TypeInfo_Struct))
        return true;
    // Windows DLLs with static druntime using `gc_setProxy` pass their own
    // `TypeInfo_Struct` ClassInfo instance; fall back to its canonical name
    // so DLL structs still get `BlkAttr.STRUCTFINAL`.
    return ci !is null && ci.name == typeid(TypeInfo_Struct).name;
}

private void adjustAttrs(ref uint attrs, const TypeInfo ti) nothrow @nogc
{
    if ((attrs & BlkAttr.FINALIZE) && ti !is null && isStructTypeInfo(ti))
        attrs |= BlkAttr.STRUCTFINAL;
    else
        attrs &= ~BlkAttr.STRUCTFINAL;
}

/// Writes finalizer/array metadata into a fresh block (druntime convention)
/// and returns the user-visible part.
private void[] setupMetadata(void[] block, uint bits, size_t padding, size_t used, size_t alignment, const TypeInfo ti) nothrow
{
    import core.internal.gc.blockmeta : __arrayStart, __arrayAllocCapacity;

    BlkInfo info;
    info.base = block.ptr;
    info.size = block.length;
    info.attr = bits;
    setBlockMeta(info, ti, alignment);
    if (bits & BlkAttr.APPENDABLE)
    {
        const tiSize = (bits & BlkAttr.STRUCTFINAL) ? (void*).sizeof : 0;
        const ok = setArrayUsed(info, used, false, size_t.max, tiSize);
        assert(ok);
        const cap = __arrayAllocCapacity(info);
        return __arrayStart(info)[0 .. cap];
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

private void updateMaxTicks(ref shared long target, long deadline) nothrow @nogc
{
    for (;;)
    {
        const cur = atomicLoad!(MemoryOrder.acq)(target);
        if (deadline <= cur || cas(&target, cur, deadline))
            return;
    }
}

private long cooldownNsForPause(long pauseNs) nothrow @nogc
{
    if (pauseNs < regionMinCooldownNs)
        return regionMinCooldownNs;
    if (pauseNs > regionMaxCooldownNs)
        return regionMaxCooldownNs;
    return pauseNs;
}

/// Wait outside all locks until monotonic tick `untilTicks` is reached.
private void paceWaitUntil(long untilTicks) nothrow @nogc
{
    for (;;)
    {
        const now = MonoTime.currTime.ticks;
        if (now >= untilTicks)
            return;
        const remNs = convClockFreq(untilTicks - now, MonoTime.ticksPerSecond, 1_000_000_000);
        if (remNs >= regionSleepThresholdNs)
            Thread.sleep(dur!"nsecs"(remNs));
        else
            Thread.yield();
    }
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
    OsVec!RegionMember parked; /// scratch: members parked by a collection
    version (Windows)
        OsVec!WinParkedContext parkedWin; /// scratch: captured Windows contexts
    long lastPauseNs;
    long maxPauseNs;
    /// Monotonic tick deadline before which the next collection of this region
    /// waits outside all locks after parking other members.
    shared long cooldownUntilTicks;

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
        bool already;
        {
            lock.lock();
            scope (exit) lock.unlock();
            already = isMember(h);
            if (!already)
                members.push(RegionMember(t, h));
        }
        if (!already)
        {
            scope (failure) removeMember(h);
            h.regions.push(&this);
        }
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

private bool leaveRegion(ThreadHeap* h, Region* r) nothrow @nogc
{
    const removed = r.removeMember(h);
    foreach (i; 0 .. h.regions.len)
        if (h.regions.ptr[i] is r)
        {
            h.regions.removeAt(i);
            break;
        }
    if (h.redirect is r)
        h.redirect = null;
    return removed;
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
    AttrWord cachedAttr;

    @property AttrWord attr() const nothrow @nogc { return cachedAttr ? cachedAttr : pool.attr[gran]; }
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
        for (;;)
        {
            const d = atomicLoad(disableDepth);
            if (d <= 0)
                return;
            if (cas(&disableDepth, d, d - 1))
                return;
        }
    }

    void disable()
    {
        atomicOp!"+="(disableDepth, 1);
    }

    void collect() nothrow
    {
        if (tlsInFinalizerDepth > 0)
            return;
        auto heap = currentHeap();
        if (atomicLoad!(MemoryOrder.acq)(heap.collecting) || heap.inFinalizer)
            return;
        collectHeap(heap);
        // Also collect the regions this thread belongs to (this parks their
        // other members, never anyone else).
        for (size_t i = 0; i < heap.regions.len; i++)
            collectRegion(heap.regions.ptr[i]);
    }

    void minimize() nothrow
    {
        if (tlsInFinalizerDepth > 0 || atomicLoad!(MemoryOrder.acq)(runFinalizersActive) > 0)
            return;
        auto heap = currentHeap();
        if (atomicLoad!(MemoryOrder.acq)(heap.collecting) || heap.inFinalizer)
            return;
        releaseEmptyPools(heap, 1);
        foreach (i; 0 .. heap.regions.len)
        {
            auto r = heap.regions.ptr[i];
            r.lock.lock();
            scope (exit) r.lock.unlock();
            if (!atomicLoad!(MemoryOrder.acq)(r.heap.collecting) && !r.heap.inFinalizer)
                releaseEmptyPools(r.heap, 1);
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
        scope (exit) globalLock.unlock();
        if (lookupGlobal(p, b) && b.base is p)
            return b.attr & A_MASK;
        return 0;
    }

    uint setAttr(void* p, uint mask) nothrow
    {
        return changeAttr(p, cast(AttrWord)(mask & A_MASK), true);
    }

    uint clrAttr(void* p, uint mask) nothrow
    {
        return changeAttr(p, cast(AttrWord)(mask & A_MASK), false);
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
        if (tlsInFinalizerDepth > 0 || heap.inFinalizer)
            onInvalidMemoryOperationError();

        Blk b;
        if (lookupLocal(p, b))
        {
            if (b.base !is p)
                return null;
            if (resizeInPlace(heap, b, p, size, bits))
                return p;
            // Stay on the private heap regardless of `heap.redirect`.
            auto np = allocObject(heap, null, size, bits, ti, false);
            if (np is null)
                return null;
            memcpy(np, p, size < b.size ? size : b.size);
            freeLocal(heap, b);
            return np;
        }

        if (auto r = lockRegionOf(p, b))
        {
            if (b.base !is p)
            {
                r.lock.unlock();
                return null;
            }
            if (!heap.inRegion(r))
            {
                // Non-member: do not allocate into `r` or trigger `collectRegion(r)`
                // while holding an unscanned stack reference `p`. Copy out like a
                // foreign block instead.
                enum uint strip = BlkAttr.APPENDABLE | BlkAttr.FINALIZE | BlkAttr.STRUCTFINAL;
                const osz = b.size;
                const oattr = b.attr & A_MASK;
                r.lock.unlock();
                auto np = malloc(size, bits ? bits : (oattr & ~strip), ti);
                if (np is null)
                    return null;
                memcpy(np, p, size < osz ? size : osz);
                return np;
            }
            // Region block owned by a member: resized under the region lock;
            // a new block stays in the same region.
            if (resizeInPlace(r.heap, b, p, size, bits))
            {
                r.lock.unlock();
                return p;
            }
            const osz = b.size;
            r.lock.unlock();
            auto np = allocObject(heap, r, size, bits, ti, false);
            if (np is null)
                return null;
            memcpy(np, p, size < osz ? size : osz);
            if (auto r2 = lockRegionOf(p, b))
            {
                scope (exit) r2.lock.unlock();
                if (r2 is r && b.base is p && !r.heap.inFinalizer
                    && atomicLoad!(MemoryOrder.acq)(runFinalizersActive) == 0)
                    freeLocal(r.heap, b);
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
        if (np is null)
            return null;
        memcpy(np, p, size < osz ? size : osz);
        return np;
    }

    size_t extend(void* p, size_t minsize, size_t maxsize, const TypeInfo ti) nothrow
    {
        if (!p)
            return 0;
        if (tlsInFinalizerDepth > 0)
            onInvalidMemoryOperationError();
        Blk b;
        if (lookupLocal(p, b))
            return b.base is p ? extendIn(currentHeap(), b, p, minsize, maxsize) : 0;
        if (auto r = lockRegionOf(p, b))
        {
            scope (exit) r.lock.unlock();
            return b.base is p ? extendIn(r.heap, b, p, minsize, maxsize) : 0;
        }
        return 0;
    }

    size_t reserve(size_t size) nothrow
    {
        if (!size)
            return 0;
        auto heap = currentHeap();
        if (tlsInFinalizerDepth > 0 || heap.inFinalizer)
            onInvalidMemoryOperationError();
        size_t rounded = void;
        if (!roundUpPagesChecked(size, rounded))
            onOutOfMemoryError();
        auto npages = rounded / PAGESIZE;
        if (npages > uint.max)
            onOutOfMemoryError();
        if (npages < POOL_MIN_PAGES)
            npages = POOL_MIN_PAGES;
        if (auto r = heap.redirect)
        {
            r.lock.lock();
            scope (exit) r.lock.unlock();
            if (r.heap.inFinalizer)
                onInvalidMemoryOperationError();
            auto pool = Pool.create(npages, false);
            registerPool(r.heap, pool);
            return npages * PAGESIZE;
        }
        auto pool = Pool.create(npages, false);
        registerPool(heap, pool);
        return npages * PAGESIZE;
    }

    void free(void* p) nothrow @nogc
    {
        if (!p || tlsInFinalizerDepth > 0)
            return;
        if (atomicLoad!(MemoryOrder.acq)(runFinalizersActive) > 0)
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
            scope (exit) r.lock.unlock();
            if (b.base is p && !r.heap.inFinalizer)
                freeLocal(r.heap, b);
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
        scope (exit) globalLock.unlock();
        return lookupGlobal(p, b) ? b.base : null;
    }

    size_t sizeOf(void* p) nothrow @nogc
    {
        Blk b;
        if (!p)
            return 0;
        if (lookupLocal(p, b))
            return b.base is p ? b.size : 0;
        globalLock.lock();
        scope (exit) globalLock.unlock();
        return (lookupGlobal(p, b) && b.base is p) ? b.size : 0;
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
            scope (exit) globalLock.unlock();
            if (lookupGlobal(p, b))
            {
                info.base = b.base;
                info.size = b.size;
                info.attr = b.attr & A_MASK;
            }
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
        s.totalCollectionTime = dur!"nsecs"(atomicLoad(statTotalTicks));
        s.maxCollectionTime = dur!"nsecs"(atomicLoad(statMaxTicks));
        s.totalPauseTime = dur!"nsecs"(atomicLoad(statTotalPauseTicks));
        s.maxPauseTime = dur!"nsecs"(atomicLoad(statMaxPauseTicks));
        return s;
    }

    void addRoot(void* p) nothrow @nogc
    {
        if (!p)
            return;
        rootsLock.wlock();
        scope (exit) rootsLock.wunlock();
        roots.insertBack(Root(p));
    }

    void removeRoot(void* p) nothrow @nogc
    {
        rootsLock.wlock();
        scope (exit) rootsLock.wunlock();
        foreach (ref r; roots)
        {
            if (r is p)
            {
                r = roots.back;
                roots.popBack();
                break;
            }
        }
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
        scope (exit) rootsLock.wunlock();
        ranges.insertBack(Range(p, p + sz, cast() ti));
    }

    void removeRange(void* p) nothrow @nogc
    {
        rootsLock.wlock();
        scope (exit) rootsLock.wunlock();
        foreach (ref r; ranges)
        {
            if (r.pbot is p)
            {
                r = ranges.back;
                ranges.popBack();
                break;
            }
        }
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

    private static bool claimFinalizerBit(Pool* pool, size_t gran, out AttrWord claimedAttr) nothrow @nogc
    {
        auto ap = cast(shared(AttrWord)*) &pool.attr[gran];
        for (;;)
        {
            const oldv = atomicLoad!(MemoryOrder.acq)(*ap);
            if (!(oldv & A_ALLOC) || !(oldv & BlkAttr.FINALIZE))
                return false;
            const newv = cast(AttrWord)(oldv & ~BlkAttr.FINALIZE);
            if (cas(ap, oldv, newv))
            {
                claimedAttr = oldv;
                return true;
            }
        }
    }

    /// Scan `heap` for allocated blocks with `BlkAttr.FINALIZE` whose finalizer
    /// lives in `segment`, atomically clearing `BlkAttr.FINALIZE` and appending
    /// claimed entries to `workPtr[0 .. workCap]`. Returns true if `workCap`
    /// filled and more matching blocks may remain.
    private static bool collectHeapFinalizersInSegment(
        ThreadHeap* heap,
        const scope void[] segment,
        PendingFin* workPtr,
        size_t workCap,
        ref size_t workLen) nothrow
    {
        import core.internal.gc.blockmeta : __getBlockFinalizerInfo;

        if (heap is null)
            return false;
        foreach (pi; 0 .. heap.index.pools.len)
        {
            auto pool = heap.index.pools.ptr[pi];
            size_t pg = 0;
            while (pg < pool.npages)
            {
                const k = pool.loadKind(pg);
                if (k < NBINS)
                {
                    if (pool.loadHasFinal(pg))
                    {
                        const sh = binShift[k];
                        const step = (cast(size_t) 1 << sh) >> GRAN_SHIFT;
                        const per = PAGESIZE >> sh;
                        auto pbase = pool.base + pg * PAGESIZE;
                        const g0 = pg * GRANS_PER_PAGE;
                        foreach (i; 0 .. per)
                        {
                            const gran = g0 + i * step;
                            const a = pool.loadAttr(gran);
                            if ((a & A_ALLOC) && (a & BlkAttr.FINALIZE))
                            {
                                auto base = pbase + (i << sh);
                                const sz = cast(size_t) 1 << sh;
                                auto ti = __getBlockFinalizerInfo(base, sz, a & A_MASK);
                                if (rt_hasFinalizerInSegment(base, sz, ti, segment))
                                {
                                    if (workLen >= workCap)
                                        return true;
                                    AttrWord claimed = void;
                                    if (claimFinalizerBit(pool, gran, claimed))
                                        workPtr[workLen++] = PendingFin(base, sz, claimed);
                                }
                            }
                        }
                    }
                    pg++;
                }
                else if (k == PG_LARGE)
                {
                    size_t n = pool.loadInfo(pg);
                    if (n == 0 || pg + n > pool.npages)
                        n = 1;
                    if (pool.loadHasFinal(pg))
                    {
                        const gran = pg * GRANS_PER_PAGE;
                        const a = pool.loadAttr(gran);
                        if ((a & A_ALLOC) && (a & BlkAttr.FINALIZE))
                        {
                            auto base = pool.base + pg * PAGESIZE;
                            const sz = n * PAGESIZE;
                            auto ti = __getBlockFinalizerInfo(base, sz, a & A_MASK);
                            if (rt_hasFinalizerInSegment(base, sz, ti, segment))
                            {
                                if (workLen >= workCap)
                                    return true;
                                AttrWord claimed = void;
                                if (claimFinalizerBit(pool, gran, claimed))
                                    workPtr[workLen++] = PendingFin(base, sz, claimed);
                            }
                        }
                    }
                    pg += n;
                }
                else
                    pg++;
            }
        }
        return false;
    }

    private void unlinkFinPin(FinPinRange* node) nothrow @nogc
    {
        rootsLock.wlock();
        scope (exit) rootsLock.wunlock();
        for (FinPinRange** pp = &finPinHead; *pp !is null; pp = &(*pp).next)
        {
            if (*pp is node)
            {
                *pp = node.next;
                node.next = null;
                return;
            }
        }
    }

    void runFinalizers(const scope void[] segment) nothrow
    {
        if (tlsInFinalizerDepth > 0)
            return;

        version (Windows)
            initWinSuspendSupport();

        auto selfHeap = currentHeap();
        auto self = ThreadBase.getThis();

        // Publish `runFinalizersActive > 0` (seq_cst) before suspending other
        // threads so concurrent `freeLocal` / `resizeInPlace` defer freeing and
        // `collectHeap` keeps `slock` across fiber scanning while destructors
        // execute outside locks.
        atomicOp!"+="(runFinalizersActive, 1);
        scope (exit) atomicOp!"-="(runFinalizersActive, 1);

        // Pre-allocate scratch buffers outside all locks; fall back to stack
        // storage if the OS allocator refuses growth under OOM.
        PendingFin[64] stackWork = void;
        OsVec!PendingFin workVec;
        scope (exit) workVec.release();
        PendingFin* workPtr = stackWork.ptr;
        size_t workCap = stackWork.length;
        if (workVec.tryGrow(256))
        {
            workPtr = workVec.ptr;
            workCap = workVec.cap;
        }

        // Pass A: caller's private heap, all unadopted (and retiring) orphans,
        // and every other live thread's private heap.
        {
            OsVec!ThreadBase targets;
            OsVec!(ThreadHeap*) targetHeaps;
            scope (exit)
            {
                targets.release();
                targetHeaps.release();
            }
            version (Windows)
            {
                OsVec!WinParkedContext parkedWin;
                scope (exit) parkedWin.release();
            }

            size_t wantTargets = 32;
            enum uint maxRetries = 64;
            bool more = true;
            while (more)
            {
                more = false;
                uint retries = 0;
                for (;;)
                {
                    if (targets.cap < wantTargets)
                        targets.tryGrow(wantTargets);
                    if (targetHeaps.cap < wantTargets)
                        targetHeaps.tryGrow(wantTargets);
                    version (Windows)
                    {
                        if (parkedWin.cap < wantTargets)
                            parkedWin.tryGrow(wantTargets);
                    }

                    size_t workLen = 0;
                    FinPinRange pinNode;
                    bool retryNeeded = false;
                    size_t growNeed = 0;

                    {
                        regionCollectLock.lock();
                        scope (exit) regionCollectLock.unlock();

                        auto slock = threadListLock();
                        slock.lock_nothrow();
                        scope (exit) slock.unlock_nothrow();

                        rootsLock.wlock();
                        scope (exit) rootsLock.wunlock();

                        orphanLock.lock();
                        scope (exit) orphanLock.unlock();

                        size_t nOther = 0;
                        for (ThreadBase t = __traits(getMember, ThreadBase, "sm_tbeg");
                            t !is null; t = t.tupleof[tbField!"next"])
                        {
                            if (t is self || !t.isRunning)
                                continue;
                            auto hb = cast(ThreadHeap*) atomicLoad!(MemoryOrder.acq)(
                                *cast(shared(void*)*) &t.tlsGCData());
                            if (hb is null || hb is selfHeap)
                                continue;
                            nOther++;
                        }

                        size_t capAvail = targets.cap < targetHeaps.cap ? targets.cap : targetHeaps.cap;
                        version (Windows)
                        {
                            if (parkedWin.cap < capAvail)
                                capAvail = parkedWin.cap;
                        }
                        if (nOther > capAvail && nOther > wantTargets)
                        {
                            growNeed = nOther + 16;
                        }
                        else
                        {
                            targets.len = 0;
                            targetHeaps.len = 0;
                            for (ThreadBase t = __traits(getMember, ThreadBase, "sm_tbeg");
                                t !is null; t = t.tupleof[tbField!"next"])
                            {
                                if (t is self || !t.isRunning)
                                    continue;
                                auto hb = cast(ThreadHeap*) atomicLoad!(MemoryOrder.acq)(
                                    *cast(shared(void*)*) &t.tlsGCData());
                                if (hb is null || hb is selfHeap)
                                    continue;
                                if (targets.len >= capAvail)
                                    break;
                                targets.ptr[targets.len] = t;
                                targetHeaps.ptr[targetHeaps.len] = hb;
                                targets.len++;
                                targetHeaps.len++;
                            }

                            size_t lockedStructs = 0;
                            scope (exit)
                            {
                                foreach (i; 0 .. lockedStructs)
                                    targetHeaps.ptr[i].structLock.unlock();
                            }
                            foreach (i; 0 .. targetHeaps.len)
                            {
                                targetHeaps.ptr[i].structLock.lock();
                                lockedStructs = i + 1;
                            }

                            const bool finalAttempt = retries >= maxRetries;
                            version (Windows)
                            {
                                parkedWin.len = 0;
                                scope (exit)
                                {
                                    foreach (i; 0 .. parkedWin.len)
                                    {
                                        winResumeOne(parkedWin.ptr[i].hndl);
                                        parkedWin.ptr[i].regs[] = 0;
                                    }
                                    parkedWin.len = 0;
                                }
                                foreach (i; 0 .. targets.len)
                                {
                                    WinParkedContext wctx = void;
                                    final switch (winSuspendOne(targets.ptr[i], wctx))
                                    {
                                        case WinSuspendResult.suspended:
                                            parkedWin.ptr[parkedWin.len++] = wctx;
                                            break;
                                        case WinSuspendResult.exited:
                                            targets.ptr[i] = null;
                                            break;
                                        case WinSuspendResult.retryNeeded:
                                            if (finalAttempt)
                                                targets.ptr[i] = null;
                                            else
                                                retryNeeded = true;
                                            break;
                                    }
                                    if (retryNeeded)
                                        break;
                                }
                            }
                            else
                            {
                                size_t signalled = 0;
                                size_t suspendedCount = 0;
                                scope (exit)
                                {
                                    foreach (i; 0 .. suspendedCount)
                                        if (auto t = targets.ptr[i])
                                            druntimeResume(t);
                                }
                                foreach (i; 0 .. targets.len)
                                {
                                    if (druntimeSuspend(cast(Thread) cast(void*) targets.ptr[i]))
                                        signalled++;
                                    else
                                        targets.ptr[i] = null;
                                    suspendedCount = i + 1;
                                }
                                static if (suspendIsAsync)
                                {
                                    for (; signalled; --signalled)
                                        while (sem_wait(&druntimeSuspendCount) != 0)
                                            if (errno != EINTR)
                                                break;
                                }
                            }

                            if (!retryNeeded)
                            {
                                foreach (i; 0 .. targetHeaps.len)
                                {
                                    if (targets.ptr[i] is null)
                                        continue;
                                    auto hb = targetHeaps.ptr[i];
                                    if (atomicLoad!(MemoryOrder.seq)(hb.collecting)
                                        || atomicLoad!(MemoryOrder.seq)(hb.inMutator))
                                    {
                                        if (finalAttempt)
                                            targets.ptr[i] = null;
                                        else
                                        {
                                            retryNeeded = true;
                                            break;
                                        }
                                    }
                                }
                            }

                            if (!retryNeeded)
                            {
                                const toUnlock = lockedStructs;
                                lockedStructs = 0;
                                foreach (i; 0 .. toUnlock)
                                    targetHeaps.ptr[i].structLock.unlock();

                                if (!atomicLoad!(MemoryOrder.acq)(selfHeap.collecting))
                                {
                                    if (collectHeapFinalizersInSegment(selfHeap, segment, workPtr, workCap, workLen))
                                        more = true;
                                }
                                if (!more)
                                {
                                    for (auto o = orphanList; o !is null; o = o.nextOrphan)
                                    {
                                        if (collectHeapFinalizersInSegment(o, segment, workPtr, workCap, workLen))
                                        {
                                            more = true;
                                            break;
                                        }
                                    }
                                }
                                if (!more)
                                {
                                    foreach (i; 0 .. targetHeaps.len)
                                    {
                                        if (targets.ptr[i] is null)
                                            continue;
                                        if (collectHeapFinalizersInSegment(targetHeaps.ptr[i], segment, workPtr, workCap, workLen))
                                        {
                                            more = true;
                                            break;
                                        }
                                    }
                                }
                                if (workLen > 0)
                                {
                                    pinNode.ptr = workPtr;
                                    pinNode.len = workLen;
                                    pinNode.next = finPinHead;
                                    finPinHead = &pinNode;
                                }
                            }
                        }
                    }

                    if (growNeed > 0)
                    {
                        wantTargets = growNeed;
                        continue;
                    }
                    if (retryNeeded)
                    {
                        if (++retries <= 4)
                            Thread.yield();
                        else
                            Thread.sleep(dur!"msecs"(1));
                        continue;
                    }

                    if (workLen > 0)
                    {
                        {
                            ++tlsInFinalizerDepth;
                            scope (exit) --tlsInFinalizerDepth;
                            foreach (i; 0 .. workLen)
                                finalizeBlock(workPtr[i].base, workPtr[i].size, workPtr[i].attr);
                        }
                        unlinkFinPin(&pinNode);
                    }
                    break;
                }
            }
        }

        // Pass B: finalize matching objects in every shared region. Finalizers
        // execute outside `r.lock` while pinned via `finPinHead`.
        size_t nRegions;
        {
            regionsLock.lock();
            scope (exit) regionsLock.unlock();
            nRegions = regionTable.len;
        }
        foreach (ri; 0 .. nRegions)
        {
            Region* r;
            {
                regionsLock.lock();
                scope (exit) regionsLock.unlock();
                if (ri >= regionTable.len)
                    break;
                r = regionTable.ptr[ri];
            }
            if (r is null || r.lock.heldByMe())
                continue;

            bool more = true;
            while (more)
            {
                more = false;
                size_t workLen = 0;
                FinPinRange pinNode;
                {
                    r.lock.lock();
                    scope (exit) r.lock.unlock();
                    if (atomicLoad!(MemoryOrder.acq)(r.heap.collecting) || r.heap.inFinalizer)
                        break;
                    rootsLock.wlock();
                    scope (exit) rootsLock.wunlock();
                    if (collectHeapFinalizersInSegment(r.heap, segment, workPtr, workCap, workLen))
                        more = true;
                    if (workLen > 0)
                    {
                        pinNode.ptr = workPtr;
                        pinNode.len = workLen;
                        pinNode.next = finPinHead;
                        finPinHead = &pinNode;
                    }
                }
                if (workLen > 0)
                {
                    {
                        ++tlsInFinalizerDepth;
                        scope (exit) --tlsInFinalizerDepth;
                        foreach (i; 0 .. workLen)
                            finalizeBlock(workPtr[i].base, workPtr[i].size, workPtr[i].attr);
                    }
                    unlinkFinPin(&pinNode);
                }
            }
        }
    }

    bool inFinalizer() nothrow @nogc @safe
    {
        return (() @trusted {
            if (tlsInFinalizerDepth > 0)
                return true;
            auto h = tlsHeap;
            return h !is null && h.inFinalizer;
        })();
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

        if (tlsInFinalizerDepth > 0)
            onInvalidMemoryOperationError();
        BlkInfo info;
        Region* r;
        if (arrayInfo(ptr, info, r) == Owner.none)
            return null;
        scope (exit)
            if (r)
                r.lock.unlock();
        const used = atomic ? __arrayAllocLengthAtomic(info) : __arrayAllocLength(info);
        return __arrayStart(info)[0 .. used];
    }

    bool expandArrayUsed(void[] slice, size_t newUsed, bool atomic = false) nothrow @trusted
    {
        import core.internal.gc.blockmeta : __arrayStart;

        if (tlsInFinalizerDepth > 0)
            onInvalidMemoryOperationError();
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

        const start = __arrayStart(info);
        if (slice.ptr < start)
            return false;
        const offset = cast(size_t)(slice.ptr - start);
        bool overflow;
        newUsed = addu(newUsed, offset, overflow);
        if (overflow)
            return false;
        const existingUsed = addu(slice.length, offset, overflow);
        if (overflow)
            return false;
        const tiSize = (info.attr & BlkAttr.STRUCTFINAL) ? size_t.sizeof : 0;
        if (setArrayUsed(info, newUsed, atomic, existingUsed, tiSize))
            return true;
        if (info.size < PAGESIZE)
            return false;
        // Large block: only attempt to grow if `newUsed` actually exceeds
        // current capacity (otherwise `setArrayUsed` failed because this slice
        // does not sit at the end of the array).
        const pad = largePad(info.base);
        if (info.size <= pad)
            return false;
        const cap = info.size - pad;
        if (newUsed <= cap)
            return false;
        const need = newUsed - cap;
        bool maxOverflow;
        const maxExt = addu(need, newUsed >> 1, maxOverflow);
        const ext = extendBase(heap, info.base, need, maxOverflow ? need : maxExt);
        if (!ext)
            return false;
        info.size = ext;
        return setArrayUsed(info, newUsed, atomic, existingUsed, tiSize);
    }

    size_t reserveArrayCapacity(void[] slice, size_t request, bool atomic = false) nothrow @trusted
    {
        import core.internal.gc.blockmeta : __arrayStart, __arrayAllocLength, __arrayAllocLengthAtomic, __arrayAllocCapacity;

        if (tlsInFinalizerDepth > 0)
            onInvalidMemoryOperationError();
        BlkInfo info;
        Region* r;
        const own = arrayInfo(slice.ptr, info, r);
        if (own == Owner.none)
            return 0;
        scope (exit)
            if (r)
                r.lock.unlock();
        const start = __arrayStart(info);
        if (slice.ptr < start)
            return 0;
        const offset = cast(size_t)(slice.ptr - start);
        bool overflow;
        request = addu(request, offset, overflow);
        if (overflow)
            return 0;
        const existingUsed = addu(slice.length, offset, overflow);
        if (overflow)
            return 0;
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
        return cap > offset ? cap - offset : 0;
    }

    bool shrinkArrayUsed(void[] slice, size_t existingUsed, bool atomic = false) nothrow
    {
        import core.internal.gc.blockmeta : __arrayStart;

        if (tlsInFinalizerDepth > 0)
            onInvalidMemoryOperationError();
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
        const start = __arrayStart(info);
        if (slice.ptr < start)
            return false;
        const offset = cast(size_t)(slice.ptr - start);
        bool overflow;
        existingUsed = addu(existingUsed, offset, overflow);
        if (overflow)
            return false;
        const newUsed = addu(slice.length, offset, overflow);
        if (overflow)
            return false;
        const tiSize = (info.attr & BlkAttr.STRUCTFINAL) ? size_t.sizeof : 0;
        return setArrayUsed(info, newUsed, atomic, existingUsed, tiSize);
    }

    void initThread(ThreadBase t) nothrow @nogc
    {
        if (tlsHeap !is null)
            atomicStore!(MemoryOrder.rel)(*cast(shared(void*)*) &t.tlsGCData(), cast(shared void*) tlsHeap);
    }

    void cleanupThread(ThreadBase t) nothrow @nogc
    {
        // Runs on the exiting thread. Blocks may still be referenced by other
        // threads (results handed off, message queues), so nothing is freed
        // here: the pools are handed to `orphanList` for adoption.
        //
        // Publish `h` onto `orphanList` with `retiring = true` BEFORE calling
        // `removeMember` on each region so a concurrent `collectRegion` never
        // observes a gap where `h` is in neither `r.members` nor `orphanList`,
        // while `adoptOrphans` leaves retiring heaps intact until detach ends.
        ThreadHeap* h = (ThreadBase.getThis() is t)
            ? tlsHeap
            : cast(ThreadHeap*) atomicLoad!(MemoryOrder.acq)(*cast(shared(void*)*) &t.tlsGCData());
        if (h is null)
            return;

        h.redirect = null;
        foreach (ref c; h.cur)
            c = BinCursor.init;

        atomicStore!(MemoryOrder.rel)(h.retiring, true);
        {
            orphanLock.lock();
            scope (exit) orphanLock.unlock();
            if (h is cast(ThreadHeap*) atomicLoad!(MemoryOrder.acq)(*cast(shared(ThreadHeap*)*) &mainHeap))
                atomicStore!(MemoryOrder.rel)(*cast(shared(ThreadHeap*)*) &mainHeap, cast(shared ThreadHeap*) null);
            h.nextOrphan = orphanList;
            orphanList = h;
        }

        foreach (i; 0 .. h.regions.len)
            h.regions.ptr[i].removeMember(h);
        h.regions.len = 0;

        if (tlsHeap is h)
            tlsHeap = null;
        atomicStore!(MemoryOrder.rel)(*cast(shared(void*)*) &t.tlsGCData(), cast(shared void*) null);

        // Clear `retiring` and increment `orphanCount` atomically under
        // `orphanLock` so `adoptOrphans` can never adopt `h` and decrement
        // `orphanCount` before the matching increment runs.
        {
            orphanLock.lock();
            scope (exit) orphanLock.unlock();
            atomicStore!(MemoryOrder.rel)(h.retiring, false);
            atomicOp!"+="(orphanCount, 1);
        }
    }

    // -- shared regions ----------------------------------------------------

    /// Allocate in region `r` (caller must be a member).
    void* regionAllocBlock(Region* r, size_t needed, uint bits, out size_t bsz) nothrow
    {
        if (tlsInFinalizerDepth > 0)
            onInvalidMemoryOperationError();
        auto rh = r.heap;
        if (!r.lock.heldByMe()
            && atomicLoad!(MemoryOrder.raw)(*cast(shared(size_t)*) &rh.allocSinceCollect)
                >= atomicLoad!(MemoryOrder.raw)(*cast(shared(size_t)*) &rh.threshold)
            && atomicLoad(disableDepth) <= 0)
        {
            collectRegion(r, true);
        }
        r.lock.lock();
        scope (exit) r.lock.unlock();
        if (rh.inFinalizer)
            onInvalidMemoryOperationError();
        auto p = allocBlock(rh, needed, bits, bsz);
        if (auto own = tlsHeap)
            own.allocatedTotal += bsz;
        return p;
    }

    /// Collect region `r`: suspend its members only, mark from their roots
    /// and private heaps, resume them, then sweep the region.
    void collectRegion(Region* r, bool onlyIfThreshold = false) nothrow
    {
        if (tlsInFinalizerDepth > 0 || r.lock.heldByMe())
            return; // called from a finalizer
        if (onlyIfThreshold
            && atomicLoad!(MemoryOrder.raw)(*cast(shared(size_t)*) &r.heap.allocSinceCollect)
                < atomicLoad!(MemoryOrder.raw)(*cast(shared(size_t)*) &r.heap.threshold))
            return;
        version (Windows)
            initWinSuspendSupport();
        auto self = ThreadBase.getThis();

        // Wait out any active region cooldown before contending on locks.
        const preUntil = atomicLoad!(MemoryOrder.acq)(r.cooldownUntilTicks);
        if (preUntil > 0)
            paceWaitUntil(preUntil);

        version (Windows)
            uint parkRetries = 0;

        auto rh = r.heap;
        MonoTime t0;
        long pauseNs = 0;
        size_t parkedOthers = 0;
        bool collectLockHeld = false;
        bool regionLockHeld = false;
        bool collectingSet = false;

        scope (exit)
        {
            if (collectingSet)
                atomicStore!(MemoryOrder.rel)(rh.collecting, false);
            if (regionLockHeld)
                r.lock.unlock();
            if (collectLockHeld)
                regionCollectLock.unlock();
        }

        // Acquire locks in canonical order (`regionCollectLock -> r.lock ->
        // slock -> rootsLock.rlock -> orphanLock -> m.heap.structLock`),
        // honour cooldowns outside all locks, and park+mark all other members.
        // On Windows, if a member's thread context still cannot be captured
        // after inline retries, back out completely (resume every suspended
        // member, release all locks) and retry — never sweep while an
        // unscanned running member is live.
        for (;;)
        {
            regionCollectLock.lock();
            collectLockHeld = true;
            r.lock.lock();
            regionLockHeld = true;

            if ((onlyIfThreshold && rh.allocSinceCollect < rh.threshold)
                || atomicLoad!(MemoryOrder.acq)(rh.collecting) || rh.inFinalizer)
                return;

            // Re-check under r.lock against racing collectors and overlapping
            // regions that just parked one of our members.
            long needUntil = atomicLoad!(MemoryOrder.acq)(r.cooldownUntilTicks);
            foreach (i; 0 .. r.members.len)
            {
                auto m = r.members.ptr[i];
                if (m.thread !is self)
                {
                    const mt = atomicLoad!(MemoryOrder.acq)(m.heap.parkedUntilTicks);
                    if (mt > needUntil)
                        needUntil = mt;
                }
            }
            if (needUntil > 0 && needUntil > MonoTime.currTime.ticks)
            {
                regionLockHeld = false;
                r.lock.unlock();
                collectLockHeld = false;
                regionCollectLock.unlock();
                paceWaitUntil(needUntil);
                continue;
            }

            // Pre-reserve scratch buffers BEFORE taking slock/rootsLock/orphanLock
            // so OOM can never throw while lock barriers or suspends are active.
            if (r.parked.cap < r.members.len && !r.parked.tryGrow(r.members.len))
                return;
            version (Windows)
            {
                if (r.parkedWin.cap < r.members.len && !r.parkedWin.tryGrow(r.members.len))
                    return;
            }

            t0 = MonoTime.currTime;
            atomicStore!(MemoryOrder.rel)(rh.collecting, true);
            collectingSet = true;
            rh.markOverflow = false;
            foreach (pi; 0 .. rh.index.pools.len)
                rh.index.pools.ptr[pi].clearMarks();

            pauseNs = 0;
            parkedOthers = 0;
            bool parkRetryNeeded = false;
            {
                // Lock barriers, taken before anyone is suspended so that no member
                // is parked while holding a lock this collection needs: the thread
                // list, global roots, the orphan list, and every member's pool index.
                auto slock = threadListLock();
                slock.lock_nothrow();
                scope (exit) slock.unlock_nothrow();

                rootsLock.rlock();
                scope (exit) rootsLock.runlock();

                orphanLock.lock();
                scope (exit) orphanLock.unlock();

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
                    r.parked.ptr[r.parked.len++] = m;
                }

                size_t lockedStructs = 0;
                scope (exit)
                {
                    foreach (i; 0 .. lockedStructs)
                        if (r.members.ptr[i].thread !is self)
                            r.members.ptr[i].heap.structLock.unlock();
                }
                foreach (i; 0 .. r.members.len)
                {
                    if (r.members.ptr[i].thread !is self)
                        r.members.ptr[i].heap.structLock.lock();
                    lockedStructs = i + 1;
                }

                const tPark = MonoTime.currTime;
                version (Windows)
                {
                    r.parkedWin.len = 0;
                    scope (exit)
                    {
                        foreach (i; 0 .. r.parkedWin.len)
                        {
                            winResumeOne(r.parkedWin.ptr[i].hndl);
                            r.parkedWin.ptr[i].regs[] = 0;
                        }
                        r.parkedWin.len = 0;
                    }
                    foreach (i; 0 .. r.parked.len)
                    {
                        WinParkedContext wctx = void;
                        final switch (winSuspendOne(r.parked.ptr[i].thread, wctx))
                        {
                            case WinSuspendResult.suspended:
                                r.parkedWin.ptr[r.parkedWin.len++] = wctx;
                                parkedOthers++;
                                break;
                            case WinSuspendResult.exited:
                                r.parked.ptr[i] = RegionMember.init; // exited meanwhile
                                break;
                            case WinSuspendResult.retryNeeded:
                                parkRetryNeeded = true;
                                break;
                        }
                        if (parkRetryNeeded)
                            break;
                    }
                }
                else
                {
                    size_t signalled = 0;
                    size_t suspendedCount = 0;
                    scope (exit)
                    {
                        foreach (i; 0 .. suspendedCount)
                            if (auto t = r.parked.ptr[i].thread)
                                druntimeResume(t);
                    }
                    foreach (i; 0 .. r.parked.len)
                    {
                        if (druntimeSuspend(cast(Thread) cast(void*) r.parked.ptr[i].thread))
                        {
                            signalled++;
                            parkedOthers++;
                        }
                        else
                            r.parked.ptr[i] = RegionMember.init; // exited meanwhile
                        suspendedCount = i + 1;
                    }
                    static if (suspendIsAsync)
                    {
                        for (; signalled; --signalled)
                            while (sem_wait(&druntimeSuspendCount) != 0)
                                if (errno != EINTR)
                                    break;
                    }
                }

                if (!parkRetryNeeded)
                {
                    // Release structLocks now that every listed running member is parked.
                    const toUnlock = lockedStructs;
                    lockedStructs = 0;
                    foreach (i; 0 .. toUnlock)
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
                    version (Windows)
                    {
                        foreach (i; 0 .. r.parkedWin.len)
                            scanParkedWinThread(r.parkedWin.ptr[i], rh);
                    }
                    else
                    {
                        foreach (i; 0 .. r.parked.len)
                            if (auto t = r.parked.ptr[i].thread)
                                scanParkedThread(t, rh);
                    }
                    foreach (i; 0 .. r.members.len)
                    {
                        auto m = r.members.ptr[i];
                        if (m.thread is self)
                            continue;
                        bool wasParked = false;
                        foreach (j; 0 .. r.parked.len)
                            if (r.parked.ptr[j].thread is m.thread)
                            {
                                wasParked = true;
                                break;
                            }
                        if (wasParked)
                            scanHeapContents(m.heap, rh);
                        else
                        {
                            // Member was not parked (e.g. detached via thread_detachThis
                            // or exiting): guard pool index access with structLock.
                            m.heap.structLock.lock();
                            scope (exit) m.heap.structLock.unlock();
                            scanHeapContents(m.heap, rh);
                        }
                    }
                    for (auto o = orphanList; o !is null; o = o.nextOrphan)
                        scanHeapContents(o, rh);
                    scanRegionFibers(rh, selfMember ? self : null, selfMember ? tlsHeap : null,
                        r.parked.ptr[0 .. r.parked.len]);
                    foreach (ref rt; roots)
                        markCandidate(rh, rt.proot);
                    foreach (ref rg; ranges)
                        scanRange(rh, rg.pbot, rg.ptop);
                    for (auto fp = finPinHead; fp !is null; fp = fp.next)
                        foreach (fi; 0 .. fp.len)
                            markCandidate(rh, fp.ptr[fi].base);
                    drain(rh);

                    version (Windows)
                    {
                        const toResume = r.parkedWin.len;
                        r.parkedWin.len = 0;
                        foreach (i; 0 .. toResume)
                        {
                            winResumeOne(r.parkedWin.ptr[i].hndl);
                            r.parkedWin.ptr[i].regs[] = 0;
                        }
                    }
                    else
                    {
                        const toResume = suspendedCount;
                        suspendedCount = 0;
                        foreach (i; 0 .. toResume)
                            if (auto t = r.parked.ptr[i].thread)
                                druntimeResume(t);
                    }
                    pauseNs = (MonoTime.currTime - tPark).total!"nsecs";
                }
            }

            version (Windows)
            {
                if (parkRetryNeeded)
                {
                    collectingSet = false;
                    atomicStore!(MemoryOrder.rel)(rh.collecting, false);
                    regionLockHeld = false;
                    r.lock.unlock();
                    collectLockHeld = false;
                    regionCollectLock.unlock();
                    if (++parkRetries >= winParkMaxRetries)
                        return; // Back out cleanly without sweeping.
                    if (parkRetries <= 4)
                        Thread.yield();
                    else
                        Thread.sleep(dur!"msecs"(1));
                    continue;
                }
            }
            break;
        }

        // Record per-member recovery deadline BEFORE releasing regionCollectLock
        // so overlapping regions cannot re-park these members during our sweep.
        // Every parked heap is still alive because `r.lock` blocks `removeMember`.
        if (parkedOthers > 0)
        {
            const waitNs = cooldownNsForPause(pauseNs);
            const memberDeadline = (MonoTime.currTime + dur!"nsecs"(waitNs)).ticks;
            foreach (j; 0 .. r.parked.len)
                if (auto ph = r.parked.ptr[j].heap)
                    updateMaxTicks(ph.parkedUntilTicks, memberDeadline);
        }

        collectLockHeld = false;
        regionCollectLock.unlock();

        // Clear allocator cursors/partial lists only once park+mark has
        // succeeded and we are committed to running `sweep(rh)`.
        foreach (ref c; rh.cur)
            c = BinCursor.init;
        foreach (ref l; rh.partial)
            l.len = 0;

        // Sweep with members running again. The region lock stays held, so
        // nothing allocates into the region until the sweep is done.
        // Finalizers run on this thread with `tlsInFinalizerDepth > 0`.
        auto own = tlsHeap;
        Region* savedRedirect = own ? own.redirect : null;
        if (own)
            own.redirect = null;
        scope (exit)
            if (own)
                own.redirect = savedRedirect;
        sweep(rh);

        rh.numCollections++;
        atomicStore!(MemoryOrder.raw)(*cast(shared(size_t)*) &rh.allocSinceCollect, cast(size_t) 0);
        const newThresh = rh.usedBytes > minCollectThreshold ? rh.usedBytes : minCollectThreshold;
        atomicStore!(MemoryOrder.raw)(*cast(shared(size_t)*) &rh.threshold, newThresh);
        r.lastPauseNs = pauseNs;
        if (pauseNs > r.maxPauseNs)
            r.maxPauseNs = pauseNs;
        // Record region cooldown right before releasing r.lock so waiters on
        // r.lock (attach/detach/malloc/removeMember) get an uncontended window.
        if (parkedOthers > 0)
        {
            const waitNs = cooldownNsForPause(pauseNs);
            const regionDeadline = (MonoTime.currTime + dur!"nsecs"(waitNs)).ticks;
            updateMaxTicks(r.cooldownUntilTicks, regionDeadline);
        }

        recordCollection((MonoTime.currTime - t0).total!"nsecs", pauseNs);
    }

    version (Windows)
    {
        /// Registers, stacks (current context chain) and TLS of a parked Windows thread.
        static void scanParkedWinThread(ref WinParkedContext p, ThreadHeap* dst) nothrow
        {
            auto curr = p.thread.tupleof[tbField!"m_curr"];
            if (p.hasActiveStack)
            {
                if (p.tstack && p.bstack)
                    scanRange(dst, p.tstack, p.bstack);
                if (curr !is null)
                    for (auto w = curr.within; w !is null; w = w.within)
                        if (w.tstack && w.bstack)
                            scanRange(dst, w.tstack, w.bstack);
            }
            else if (curr !is null)
            {
                for (auto c = curr; c !is null; c = c.within)
                    if (c.tstack && c.bstack)
                        scanRange(dst, c.tstack, c.bstack);
            }
            scanRange(dst, cast(void*) p.regs.ptr, cast(void*) (p.regs.ptr + p.regs.length));
            if (auto tlsData = p.thread.tupleof[tbField!"m_tlsrtdata"])
                rt_tlsgc_scan(tlsData, (void* b, void* e) nothrow { scanRange(dst, b, e); });
            drain(dst);
        }
    }
    else
    {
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
                const k = pool.loadKind(pg);
                if (k < NBINS)
                {
                    const sh = binShift[k];
                    const step = (cast(size_t) 1 << sh) >> GRAN_SHIFT;
                    const per = PAGESIZE >> sh;
                    auto pbase = pool.base + pg * PAGESIZE;
                    const g0 = pg * GRANS_PER_PAGE;
                    foreach (i; 0 .. per)
                    {
                        const a = pool.loadAttr(g0 + i * step);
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
                    size_t n = pool.loadInfo(pg);
                    if (n == 0 || pg + n > pool.npages)
                        n = 1; // head being set up by its (parked) owner
                    const a = pool.loadAttr(pg * GRANS_PER_PAGE);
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
        return pool.locateConcurrent(p, b.base, b.size, b.gran, b.page, b.cachedAttr);
    }

    uint changeAttr(void* p, AttrWord mask, bool set) nothrow
    {
        if (tlsInFinalizerDepth > 0)
            onInvalidMemoryOperationError();
        Blk b;
        if (!p)
            return 0;
        if (lookupLocal(p, b))
        {
            if (b.base !is p)
                return 0;
            if (set && (mask & BlkAttr.FINALIZE))
                b.pool.storeHasFinal(b.page, 1);
            auto ap = cast(shared(AttrWord)*) &b.pool.attr[b.gran];
            AttrWord oldv, newv;
            do
            {
                oldv = atomicLoad!(MemoryOrder.acq)(*ap);
                if (!(oldv & A_ALLOC))
                    return 0;
                newv = set ? cast(AttrWord)(oldv | mask) : cast(AttrWord)(oldv & ~mask);
            }
            while (!cas(ap, oldv, newv));
            return newv & A_MASK;
        }
        if (auto r = lockRegionOf(p, b))
        {
            scope (exit) r.lock.unlock();
            if (b.base !is p)
                return 0;
            auto a = b.pool.loadAttr(b.gran);
            if (!(a & A_ALLOC))
                return 0;
            if (set && (mask & BlkAttr.FINALIZE))
                b.pool.storeHasFinal(b.page, 1);
            a = set ? cast(AttrWord)(a | mask) : cast(AttrWord)(a & ~mask);
            b.pool.storeAttr(b.gran, a);
            return a & A_MASK;
        }
        globalLock.lock();
        scope (exit) globalLock.unlock();
        if (!lookupGlobal(p, b) || b.base !is p)
            return 0;
        auto ap = cast(shared(AttrWord)*) &b.pool.attr[b.gran];
        AttrWord oldv, newv;
        do
        {
            oldv = atomicLoad!(MemoryOrder.acq)(*ap);
            if (!(oldv & A_ALLOC))
                return 0;
            newv = set ? cast(AttrWord)(oldv | mask) : cast(AttrWord)(oldv & ~mask);
        }
        while (!cas(ap, oldv, newv));
        if (set && (mask & BlkAttr.FINALIZE))
            b.pool.storeHasFinal(b.page, 1);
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
        // Defer publishing `BlkAttr.FINALIZE` until `setupMetadata` writes
        // `TypeInfo` and any recycled freelist word at the class vptr slot is
        // zeroed, so a concurrent `runFinalizers(segment)` never observes
        // half-initialized finalizer metadata.
        const bool deferFinal = (bits & BlkAttr.FINALIZE) != 0;
        const uint allocBits = deferFinal ? (bits & ~BlkAttr.FINALIZE) : bits;
        size_t bsz = void;
        auto p = r ? regionAllocBlock(r, needed, allocBits, bsz) : allocBlock(heap, needed, allocBits, bsz);
        auto ret = setupMetadata(p[0 .. bsz], bits, padding, size, alignment, ti);
        if (zeroAll)
            memset(ret.ptr, 0, (bits & BlkAttr.NO_SCAN) ? size : ret.length);
        else
        {
            if (deferFinal && !(bits & BlkAttr.STRUCTFINAL) && ret.length >= (void*).sizeof)
                *cast(void**) ret.ptr = null;
            if (!(bits & BlkAttr.NO_SCAN) && ret.length > size)
                memset(ret.ptr + size, 0, ret.length - size);
        }
        if (deferFinal)
            publishFinalizeAttr(heap, r, p);
        return ret.ptr;
    }

    private static void publishFinalizeAttr(ThreadHeap* heap, Region* r, void* p) nothrow @nogc
    {
        if (r !is null)
        {
            r.lock.lock();
            scope (exit) r.lock.unlock();
            auto pool = r.heap.index.find(p);
            if (pool is null)
                return;
            const off = cast(size_t)(p - pool.base);
            const pg = off >> PAGE_SHIFT;
            const gran = off >> GRAN_SHIFT;
            pool.storeHasFinal(pg, 1);
            const a = pool.loadAttr(gran);
            if (a & A_ALLOC)
                pool.storeAttr(gran, cast(AttrWord)(a | BlkAttr.FINALIZE));
            return;
        }
        auto pool = heap.index.find(p);
        if (pool is null)
            return;
        const off = cast(size_t)(p - pool.base);
        const pg = off >> PAGE_SHIFT;
        const gran = off >> GRAN_SHIFT;
        pool.storeHasFinal(pg, 1);
        const a = pool.loadAttr(gran);
        if (a & A_ALLOC)
            pool.storeAttr(gran, cast(AttrWord)(a | BlkAttr.FINALIZE));
    }

    /// Shrink or grow block `b` (base `p`) of `heap` in place. On success
    /// the attribute word is updated from `bits` (defaulted from the block).
    bool resizeInPlace(ThreadHeap* heap, ref Blk b, void* p, size_t size, ref uint bits) nothrow
    {
        enum uint strip = BlkAttr.APPENDABLE | BlkAttr.FINALIZE | BlkAttr.STRUCTFINAL;
        if (!bits)
            bits = b.attr & A_MASK & ~strip;
        if (heap.region is null)
        {
            atomicStore!(MemoryOrder.seq)(heap.inMutator, true);
            if (atomicLoad!(MemoryOrder.seq)(runFinalizersActive) > 0)
            {
                atomicStore!(MemoryOrder.rel)(heap.inMutator, false);
                return false;
            }
        }
        scope (exit)
            if (heap.region is null)
                atomicStore!(MemoryOrder.rel)(heap.inMutator, false);
        size_t al = 16;
        static if (__traits(hasMember, BlkAttr, "ALIGNMENT_MASK"))
        {
            al = blockAlignment(bits);
            if ((cast(size_t) p & (al - 1)) != 0)
                return false;
        }
        if (b.size <= MAX_SMALL)
        {
            const minSz = al > binSize[0] ? al : binSize[0];
            if (size <= b.size && (b.size <= minSz || size > b.size / 2))
            {
                b.pool.storeAttr(b.gran, cast(AttrWord)(A_ALLOC | (bits & A_MASK)));
                if (!(bits & BlkAttr.NO_SCAN))
                    memset(p + size, 0, b.size - size);
                return true;
            }
            return false;
        }
        if (size <= MAX_SMALL && al <= MAX_SMALL)
            return false;
        size_t rounded = void;
        if (!roundUpPagesChecked(size, rounded))
            return false;
        const want = rounded / PAGESIZE;
        if (want == 0 || want > uint.max)
            return false;
        const have = b.size / PAGESIZE;
        auto pool = b.pool;
        const pg = b.page;
        if (want <= have)
        {
            if (pool.dedicated && want != have)
                return false; // a dedicated pool holds exactly one block
            // Publish the smaller length first so concurrent readers never see
            // freed tail pages as part of this block.
            pool.storeInfo(pg, cast(uint) want);
            // Shrink in place: release the tail pages.
            foreach (k; pg + want .. pg + have)
            {
                pool.storeKind(k, PG_FREE);
                pool.storeInfo(k, 0u);
            }
            pool.freePages += have - want;
            if (want < have && pg + want < pool.searchHint)
                pool.searchHint = pg + want;
            heap.usedBytes -= (have - want) * PAGESIZE;
            pool.storeAttr(b.gran, cast(AttrWord)(A_ALLOC | (bits & A_MASK)));
            if (!(bits & BlkAttr.NO_SCAN))
                memset(p + size, 0, want * PAGESIZE - size);
            return true;
        }
        if (growInPlace(heap, pool, pg, have, want - have))
        {
            pool.storeAttr(b.gran, cast(AttrWord)(A_ALLOC | (bits & A_MASK)));
            if (!(bits & BlkAttr.NO_SCAN))
                memset(p + b.size, 0, want * PAGESIZE - b.size);
            return true;
        }
        return false;
    }

    /// `GC.extend` on a large block `b` (base `p`) of `heap`.
    size_t extendIn(ThreadHeap* heap, ref Blk b, void* p, size_t minsize, size_t maxsize) nothrow
    {
        if (b.size <= MAX_SMALL || maxsize < minsize)
            return 0;
        if (heap.region is null)
        {
            atomicStore!(MemoryOrder.seq)(heap.inMutator, true);
            if (atomicLoad!(MemoryOrder.seq)(runFinalizersActive) > 0)
            {
                atomicStore!(MemoryOrder.rel)(heap.inMutator, false);
                return 0;
            }
        }
        scope (exit)
            if (heap.region is null)
                atomicStore!(MemoryOrder.rel)(heap.inMutator, false);
        auto pool = b.pool;
        const have = b.size / PAGESIZE;
        size_t minRounded = void;
        if (!roundUpPagesChecked(minsize, minRounded))
            return 0;
        const minPages = minRounded / PAGESIZE;
        size_t maxRounded = void;
        const maxPages = roundUpPagesChecked(maxsize, maxRounded)
            ? maxRounded / PAGESIZE
            : (pool.npages - (b.page + have));
        size_t avail = 0;
        for (size_t k = b.page + have; k < pool.npages && pool.kind[k] == PG_FREE && avail < maxPages; k++)
            avail++;
        if (have + avail > uint.max)
            avail = uint.max - have;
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
        if (tlsInFinalizerDepth > 0 || heap.inFinalizer)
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
            if (bits & BlkAttr.FINALIZE)
                pool.storeHasFinal(off >> PAGE_SHIFT, 1);
            pool.storeAttr(off >> GRAN_SHIFT, cast(AttrWord)(A_ALLOC | (bits & A_MASK)));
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
            atomicStore!(MemoryOrder.raw)(*cast(shared(size_t)*) &heap.allocSinceCollect, heap.allocSinceCollect + nfree * cs);
            c.free = list;
            c.pool = pool;
            return list;
        }

        // Fresh page.
        PageRef r = takePages(heap, 1);
        auto pool = r.pool;
        pool.storeInfoRaw(r.pg, 0);
        pool.storeHasFinal(r.pg, 0);
        pool.storeKind(r.pg, cast(ubyte) bin);
        auto pbase = pool.base + r.pg * PAGESIZE;
        void* list = null;
        for (size_t i = perPage; i-- > 0;)
        {
            auto slot = pbase + (i << sh);
            *cast(void**) slot = list;
            list = slot;
        }
        atomicStore!(MemoryOrder.raw)(*cast(shared(size_t)*) &heap.allocSinceCollect, heap.allocSinceCollect + PAGESIZE);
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
        size_t rounded = void;
        if (!roundUpPagesChecked(needed, rounded))
            onOutOfMemoryError();
        const n = rounded / PAGESIZE;
        if (n > uint.max)
            onOutOfMemoryError();
        auto r = takePages(heap, n, alignment);
        auto pool = r.pool;
        // Publish order for concurrent `locateConcurrent`: info -> kind -> attr (last).
        pool.storeInfo(r.pg, cast(uint) n);
        foreach (k; 1 .. n)
            pool.storeInfoRaw(r.pg + k, cast(uint) k);
        pool.storeKind(r.pg, PG_LARGE);
        foreach (k; 1 .. n)
            pool.storeKind(r.pg + k, PG_CONT);
        pool.storeHasFinal(r.pg, (bits & BlkAttr.FINALIZE) ? 1 : 0);
        pool.storeAttr(r.pg * GRANS_PER_PAGE, cast(AttrWord)(A_ALLOC | (bits & A_MASK)));
        bsz = n * PAGESIZE;
        heap.usedBytes += bsz;
        heap.allocatedTotal += bsz;
        atomicStore!(MemoryOrder.raw)(*cast(shared(size_t)*) &heap.allocSinceCollect, heap.allocSinceCollect + bsz);
        return pool.base + r.pg * PAGESIZE;
    }

    bool growInPlace(ThreadHeap* heap, Pool* pool, size_t pg, size_t have, size_t extra) nothrow @nogc
    {
        if (pool.dedicated || pg + have + extra > pool.npages || have + extra > uint.max)
            return false;
        foreach (k; pg + have .. pg + have + extra)
            if (pool.kind[k] != PG_FREE)
                return false;
        foreach (k; pg + have .. pg + have + extra)
        {
            pool.storeInfoRaw(k, cast(uint)(k - pg));
            pool.storeKind(k, PG_CONT);
        }
        pool.freePages -= extra;
        pool.storeInfo(pg, cast(uint)(have + extra));
        const extraBytes = extra * PAGESIZE;
        heap.usedBytes += extraBytes;
        heap.allocatedTotal += extraBytes;
        if (heap.region !is null)
            if (auto own = tlsHeap)
                own.allocatedTotal += extraBytes;
        atomicStore!(MemoryOrder.raw)(*cast(shared(size_t)*) &heap.allocSinceCollect, heap.allocSinceCollect + extraBytes);
        return true;
    }

    void freeLocal(ThreadHeap* heap, ref Blk b) nothrow @nogc
    {
        if (heap.region is null)
        {
            atomicStore!(MemoryOrder.seq)(heap.inMutator, true);
            if (atomicLoad!(MemoryOrder.seq)(runFinalizersActive) > 0)
            {
                atomicStore!(MemoryOrder.rel)(heap.inMutator, false);
                return; // defer free while runFinalizers is active
            }
        }
        scope (exit)
            if (heap.region is null)
                atomicStore!(MemoryOrder.rel)(heap.inMutator, false);
        auto pool = b.pool;
        pool.storeAttr(b.gran, 0);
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
                if (heap.partial[k].tryPush(PageRef(pool, b.page)))
                    pool.listed[b.page] = 1;
            }
            return;
        }
        releaseLarge(heap, pool, b.page);
    }

    void releaseLarge(ThreadHeap* heap, Pool* pool, size_t pg) nothrow @nogc
    {
        const n = pool.info[pg];
        // Unpublish `A_ALLOC` first so concurrent `locateConcurrent` immediately
        // stops seeing this block before `kind` / `info` are cleared.
        pool.storeAttr(pg * GRANS_PER_PAGE, 0);
        pool.storeHasFinal(pg, 0);
        for (size_t k = pg + n; k-- > pg;)
        {
            pool.storeKind(k, PG_FREE);
            pool.storeInfo(k, 0u);
        }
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

    bool adoptOrphans(ThreadHeap* heap) nothrow @nogc
    {
        // orphanLock is held until the orphans are fully merged, so a region
        // collector sees each orphan either on the list or in `heap`.
        // Heaps with `retiring == true` are still detaching from regions and
        // stay on `orphanList` untouched until `cleanupThread` clears `retiring`.
        orphanLock.lock();
        scope (exit) orphanLock.unlock();

        ThreadHeap* ready = null;
        ThreadHeap** prev = &orphanList;
        for (auto cur = orphanList; cur !is null;)
        {
            auto next = cur.nextOrphan;
            if (atomicLoad!(MemoryOrder.acq)(cur.retiring))
            {
                prev = &cur.nextOrphan;
            }
            else
            {
                *prev = next;
                cur.nextOrphan = ready;
                ready = cur;
            }
            cur = next;
        }
        if (ready is null)
            return false;

        // Re-own only the orphaned pools (O(orphan pools), not O(global pools)).
        {
            globalLock.lock();
            scope (exit) globalLock.unlock();
            for (auto o = ready; o !is null; o = o.nextOrphan)
                foreach (pi; 0 .. o.index.pools.len)
                    o.index.pools.ptr[pi].heap = heap;
        }
        while (ready)
        {
            auto o = ready;
            ready = o.nextOrphan;
            {
                heap.structLock.lock();
                scope (exit) heap.structLock.unlock();
                foreach (pi; 0 .. o.index.pools.len)
                {
                    auto pool = o.index.pools.ptr[pi];
                    heap.index.insert(pool);
                    heap.poolPages += pool.npages;
                    // Their small pages get partial-list entries in the sweep.
                }
            }
            heap.usedBytes += o.usedBytes;
            o.destroyEmpty();
            atomicOp!"-="(orphanCount, 1);
        }
        return true;
    }

    void collectHeap(ThreadHeap* heap) nothrow
    {
        if (tlsInFinalizerDepth > 0 || atomicLoad!(MemoryOrder.acq)(heap.collecting) || heap.inFinalizer)
            return;
        auto self = ThreadBase.getThis();
        if (self is null)
            return; // unattached thread: no stack bounds, never collect

        const t0 = MonoTime.currTime;
        // Dekker store paired with `atomicOp!"+="(runFinalizersActive, 1)` in
        // `runFinalizers` and `atomicLoad!(MemoryOrder.seq)(runFinalizersActive)`
        // in `scanSuspendedFibers`.
        atomicStore!(MemoryOrder.seq)(heap.collecting, true);
        scope (exit) atomicStore!(MemoryOrder.rel)(heap.collecting, false);
        heap.markOverflow = false;

        const oc = atomicLoad(orphanCount);
        auto curMain = cast(ThreadHeap*) atomicLoad!(MemoryOrder.acq)(*cast(shared(ThreadHeap*)*) &mainHeap);
        const shouldAdopt = oc > 0 && (heap is curMain || curMain is null || oc >= orphanOverflowThreshold);
        const adopted = shouldAdopt && adoptOrphans(heap);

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

        // Roots: suspended fibers owned by this private heap (ranges are
        // snapshotted under `slock` and scanned after unlocking `slock`).
        scanSuspendedFibers(heap, self);
        drain(heap);

        // Roots: this thread's TLS.
        if (auto tlsData = self.tupleof[tbField!"m_tlsrtdata"])
            rt_tlsgc_scan(tlsData, (void* b, void* e) nothrow { scanRange(heap, b, e); });
        drain(heap);

        // Roots: global roots, ranges, and blocks pinned by `runFinalizers`.
        {
            rootsLock.rlock();
            scope (exit) rootsLock.runlock();
            foreach (ref r; roots)
                markCandidate(heap, r.proot);
            foreach (ref r; ranges)
                scanRange(heap, r.pbot, r.ptop);
            for (auto fp = finPinHead; fp !is null; fp = fp.next)
                foreach (fi; 0 .. fp.len)
                    markCandidate(heap, fp.ptr[fi].base);
        }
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

        const elapsed = (MonoTime.currTime - t0).total!"nsecs";
        recordCollection(elapsed, elapsed);
    }

    static void recordCollection(long totalTicks, long pauseTicks) nothrow @nogc
    {
        atomicOp!"+="(statCollections, 1);
        atomicOp!"+="(statTotalTicks, totalTicks);
        for (;;)
        {
            const m = atomicLoad(statMaxTicks);
            if (totalTicks <= m || cas(&statMaxTicks, m, totalTicks))
                break;
        }
        atomicOp!"+="(statTotalPauseTicks, pauseTicks);
        for (;;)
        {
            const m = atomicLoad(statMaxPauseTicks);
            if (pauseTicks <= m || cas(&statMaxPauseTicks, m, pauseTicks))
                break;
        }
    }

    /// True if `c` is a GC-allocated `StackContext` owned by `heap` (i.e.
    /// `new StackContext` inside `Fiber.allocStack()`).
    ///
    /// Because `ThreadBase.m_main` sits at a non-zero offset inside the
    /// `ThreadBase` class instance (verified by `static assert` above) and
    /// off-GC `Thread` main stacks are not in any pool, `base is c` rejects
    /// every thread main stack `&t.m_main` in O(1) without walking `sm_tbeg`.
    private static bool isHeapOwnedFiber(ThreadHeap* heap, StackContext* c) nothrow @nogc
    {
        if (heap is null || c is null)
            return false;
        auto pool = heap.index.find(c);
        if (pool is null)
            return false;
        void* base;
        size_t sz, gran, pg;
        return pool.locate(c, base, sz, gran, pg) && base is c;
    }

    /// True if `c` is on `t`'s active stack context chain (`m_curr` -> `.within`).
    /// Only call for `t is self` or a parked thread.
    private static bool isInContextChain(ThreadBase t, StackContext* c) nothrow @nogc
    {
        if (t is null || c is null)
            return false;
        for (auto w = t.tupleof[tbField!"m_curr"]; w !is null; w = w.within)
            if (w is c)
                return true;
        return false;
    }

    /// True if `within` equals `t.m_curr` for any parked member `t` in `parked`.
    /// That holds only when `t` was suspended mid-`pushContext` (between
    /// `c.within = m_curr` and `m_curr = c`) or mid-`popContext` (between
    /// `m_curr = c.within` and `c.within = null`, spanning `swapContext`).
    private static bool isParkedTransition(StackContext* within, RegionMember[] parked) nothrow @nogc
    {
        foreach (ref m; parked)
            if (m.thread !is null && m.thread.tupleof[tbField!"m_curr"] is within)
                return true;
        return false;
    }

    /// Scan suspended fibers owned by private heap `heap`.
    ///
    /// Only `StackContext`s allocated in `heap` are inspected, eliminating
    /// cross-thread TOCTOU and ARM64 weak-memory races against sibling threads'
    /// live/resetting fibers and region fibers.
    ///
    /// In the common case (`runFinalizersActive == 0`), owned `(tstack, bstack)`
    /// ranges are snapshotted under `ThreadBase.slock` and `scanRange` runs
    /// after releasing `slock`, avoiding cross-thread `slock` stalls during
    /// stack scanning. When `runFinalizersActive > 0` (Dekker-paired with
    /// `heap.collecting`), `slock` stays held across `scanRange` so concurrent
    /// `Fiber.freeStack()` cannot unmap a fiber stack mid-scan.
    static void scanSuspendedFibers(ThreadHeap* heap, ThreadBase self) nothrow
    {
        static if (__traits(compiles, __traits(getMember, ThreadBase, "sm_cbeg"))
            && __traits(compiles, __traits(getMember, ThreadBase, "sm_tbeg"))
            && __traits(compiles, __traits(getMember, ThreadBase, "slock").lock_nothrow())
            && tbField!"next" >= 0 && tbField!"m_main" >= 0)
        {
            const bool keepLock = atomicLoad!(MemoryOrder.seq)(runFinalizersActive) > 0;
            ScanRange[16] localBuf = void;
            size_t localLen = 0;
            heap.fiberRanges.len = 0;

            {
                auto lock = __traits(getMember, ThreadBase, "slock");
                lock.lock_nothrow();
                scope (exit) lock.unlock_nothrow();

                markThreadObjects(heap);

                for (StackContext* c = __traits(getMember, ThreadBase, "sm_cbeg"); c !is null; c = c.next)
                {
                    if (!isHeapOwnedFiber(heap, c))
                        continue;
                    if (isInContextChain(self, c))
                        continue;
                    auto within = cast(StackContext*) atomicLoad!(MemoryOrder.acq)(*cast(shared(StackContext*)*) &c.within);
                    if (within !is null)
                        continue;
                    auto bs = cast(void*) atomicLoad!(MemoryOrder.acq)(*cast(shared(void*)*) &c.bstack);
                    auto ts = cast(void*) atomicLoad!(MemoryOrder.acq)(*cast(shared(void*)*) &c.tstack);
                    if (ts is null || bs is null || ts is bs)
                        continue;
                    if (keepLock)
                        scanRange(heap, ts, bs);
                    else if (localLen < localBuf.length)
                        localBuf[localLen++] = ScanRange(ts, bs);
                    else if (!heap.fiberRanges.tryPush(ScanRange(ts, bs)))
                        scanRange(heap, ts, bs); // OOM fallback: scan inline under slock
                }
            }

            foreach (i; 0 .. localLen)
                scanRange(heap, localBuf[i].pbot, localBuf[i].ptop);
            foreach (i; 0 .. heap.fiberRanges.len)
                scanRange(heap, heap.fiberRanges.ptr[i].pbot, heap.fiberRanges.ptr[i].ptop);
            heap.fiberRanges.len = 0;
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

    /// Scan fibers owned by region `rh`, `selfHeap` (if `self` is a member),
    /// any parked member's private heap, or any heap on `orphanList`, plus any
    /// fiber caught mid-`pushContext`/`popContext` on a parked member.
    ///
    /// Caller holds `regionCollectLock`, `r.lock`, `ThreadBase.slock`, and
    /// `orphanLock`, with all listed running members in `parked` suspended.
    static void scanRegionFibers(
        ThreadHeap* rh,
        ThreadBase self,
        ThreadHeap* selfHeap,
        RegionMember[] parked) nothrow
    {
        markThreadObjects(rh);

        // Only check unowned contexts for `isParkedTransition` when at least
        // one parked member was suspended with `m_lock == true` (inside
        // `Fiber.switchIn`/`switchOut`), avoiding even reading `c.within` of
        // non-member fibers in the steady state.
        bool anyParkedLocked = false;
        foreach (ref m; parked)
        {
            if (m.thread !is null
                && atomicLoad!(MemoryOrder.acq)(*cast(shared(bool)*) &m.thread.tupleof[tbField!"m_lock"]))
            {
                anyParkedLocked = true;
                break;
            }
        }

        for (StackContext* c = __traits(getMember, ThreadBase, "sm_cbeg"); c !is null; c = c.next)
        {
            bool ownedBySelf = false;
            bool ownedByQuiescent = false;

            if (isHeapOwnedFiber(rh, c))
            {
                ownedByQuiescent = true;
            }
            else if (selfHeap !is null && isHeapOwnedFiber(selfHeap, c))
            {
                ownedBySelf = true;
            }
            else
            {
                foreach (ref m; parked)
                {
                    if (m.heap !is null && isHeapOwnedFiber(m.heap, c))
                    {
                        ownedByQuiescent = true;
                        break;
                    }
                }
                if (!ownedByQuiescent)
                {
                    for (auto o = orphanList; o !is null; o = o.nextOrphan)
                    {
                        if (isHeapOwnedFiber(o, c))
                        {
                            ownedByQuiescent = true;
                            break;
                        }
                    }
                }
            }

            if (ownedBySelf)
            {
                if (isInContextChain(self, c))
                    continue;
                auto within = cast(StackContext*) atomicLoad!(MemoryOrder.acq)(*cast(shared(StackContext*)*) &c.within);
                if (within !is null)
                    continue;
                auto bs = cast(void*) atomicLoad!(MemoryOrder.acq)(*cast(shared(void*)*) &c.bstack);
                auto ts = cast(void*) atomicLoad!(MemoryOrder.acq)(*cast(shared(void*)*) &c.tstack);
                if (ts !is null && bs !is null && ts !is bs)
                    scanRange(rh, ts, bs);
                continue;
            }

            if (ownedByQuiescent)
            {
                // Every thread that may execute this fiber (`r.heap`, a parked
                // member's heap, or an exited orphan) is either `self` or
                // parked. Omitting the `c.within is null` filter closes the
                // `pushContext`/`popContext` root-loss window completely.
                if (self !is null && isInContextChain(self, c))
                    continue;
                auto bs = cast(void*) atomicLoad!(MemoryOrder.acq)(*cast(shared(void*)*) &c.bstack);
                auto ts = cast(void*) atomicLoad!(MemoryOrder.acq)(*cast(shared(void*)*) &c.tstack);
                if (ts !is null && bs !is null && ts !is bs)
                    scanRange(rh, ts, bs);
                continue;
            }

            if (anyParkedLocked)
            {
                auto within = cast(StackContext*) atomicLoad!(MemoryOrder.acq)(*cast(shared(StackContext*)*) &c.within);
                if (within !is null && isParkedTransition(within, parked))
                {
                    auto bs = cast(void*) atomicLoad!(MemoryOrder.acq)(*cast(shared(void*)*) &c.bstack);
                    auto ts = cast(void*) atomicLoad!(MemoryOrder.acq)(*cast(shared(void*)*) &c.tstack);
                    if (ts !is null && bs !is null && ts !is bs)
                        scanRange(rh, ts, bs);
                }
            }
        }
        drain(rh);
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
            if (!heap.stack.tryPush(ScanRange(base, base + size)))
                heap.markOverflow = true;
    }

    static void drain(ThreadHeap* heap) nothrow @nogc
    {
        for (;;)
        {
            while (heap.stack.len)
            {
                auto r = heap.stack.pop();
                scanRange(heap, r.pbot, r.ptop);
            }
            if (!heap.markOverflow)
                break;
            // Mark stack could not grow (OOM): scan all marked scannable blocks
            // in-place until a full pass adds no new marks.
            heap.markOverflow = false;
            foreach (pi; 0 .. heap.index.pools.len)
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
                        auto pbase = pool.base + pg * PAGESIZE;
                        const g0 = pg * GRANS_PER_PAGE;
                        foreach (i; 0 .. per)
                        {
                            const g = g0 + i * step;
                            const a = pool.attr[g];
                            if ((a & A_ALLOC) && !(a & BlkAttr.NO_SCAN) && pool.isMarked(g))
                            {
                                auto blk = pbase + (i << sh);
                                scanRange(heap, blk, blk + (cast(size_t) 1 << sh));
                            }
                        }
                        pg++;
                    }
                    else if (k == PG_LARGE)
                    {
                        const n = pool.info[pg];
                        const g = pg * GRANS_PER_PAGE;
                        const a = pool.attr[g];
                        if ((a & A_ALLOC) && !(a & BlkAttr.NO_SCAN) && pool.isMarked(g))
                        {
                            auto blk = pool.base + pg * PAGESIZE;
                            scanRange(heap, blk, blk + n * PAGESIZE);
                        }
                        pg += n ? n : 1;
                    }
                    else
                        pg++;
                }
            }
        }
    }

    static void finalizeBlock(void* base, size_t size, AttrWord a) nothrow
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
        {
            ++tlsInFinalizerDepth;
            heap.inFinalizer = true;
            scope (exit)
            {
                heap.inFinalizer = false;
                --tlsInFinalizerDepth;
            }
            foreach (pi; 0 .. heap.index.pools.len)
            {
                auto pool = heap.index.pools.ptr[pi];
                foreach (pg; 0 .. pool.npages)
                {
                    if (!pool.loadHasFinal(pg))
                        continue;
                    forEachBlockInPage(pool, pg, (void* base, size_t size, size_t gran) nothrow {
                        if (!pool.isMarked(gran))
                        {
                            AttrWord claimed = void;
                            if (claimFinalizerBit(pool, gran, claimed))
                                finalizeBlock(base, size, claimed);
                        }
                    });
                }
            }
        }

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
                        const a = pool.loadAttr(g);
                        if (a & A_ALLOC)
                        {
                            if (pool.isMarked(g))
                            {
                                live++;
                                fin |= cast(ubyte)(a & BlkAttr.FINALIZE);
                                continue;
                            }
                            pool.storeAttr(g, 0);
                            heap.usedBytes -= cast(size_t) 1 << sh;
                        }
                        nfree++;
                    }
                    if (live == 0)
                    {
                        pool.storeKind(pg, PG_FREE);
                        pool.listed[pg] = 0;
                        pool.storeHasFinal(pg, 0);
                        pool.freePages++;
                        if (pg < pool.searchHint)
                            pool.searchHint = pg;
                    }
                    else
                    {
                        pool.storeHasFinal(pg, fin);
                        if (nfree && heap.partial[k].tryPush(PageRef(pool, pg)))
                            pool.listed[pg] = 1;
                        else
                            pool.listed[pg] = 0;
                    }
                    pg++;
                }
                else if (k == PG_LARGE)
                {
                    const n = pool.info[pg];
                    const g = pg * GRANS_PER_PAGE;
                    if ((pool.loadAttr(g) & A_ALLOC) && !pool.isMarked(g))
                    {
                        heap.usedBytes -= n * PAGESIZE;
                        if (pool.dedicated)
                        {
                            pool.storeAttr(g, 0);
                            break; // whole pool dies below
                        }
                        releaseLarge(heap, pool, pg);
                    }
                    pg += n;
                }
                else
                    pg++;
            }
            if (pool.dedicated && !(pool.loadAttr(pool.headPage * GRANS_PER_PAGE) & A_ALLOC))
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

/// Version string of this collector (primary source: root `VERSION`).
extern (C) const(char)* _d_tgc_version() nothrow @nogc
{
    // Strip trailing newline from the root VERSION file.
    enum string raw = import("VERSION");
    enum string ver = (raw.length && (raw[$ - 1] == '\n' || raw[$ - 1] == '\r')
        ? raw[0 .. $ - (raw.length >= 2 && raw[$ - 2] == '\r' ? 2 : 1)]
        : raw) ~ '\0';
    return ver.ptr;
}

/// Create a partitioned shared region; returns its id (never 0).
extern (C) uint _d_tgc_region_create() nothrow @nogc
{
    if (tlsInFinalizerDepth > 0)
        onInvalidMemoryOperationError();
    regionsLock.lock();
    scope (exit) regionsLock.unlock();
    if (regionTable.len == regionTable.cap)
        regionTable.grow(regionTable.len + 1);
    const id = cast(uint)(regionTable.len + 1);
    auto r = Region.create(id);
    regionTable.ptr[regionTable.len++] = r;
    return id;
}

/// Make the calling thread a member of `regionId`.
extern (C) bool _d_tgc_region_attach(uint regionId) nothrow @nogc
{
    if (tlsInFinalizerDepth > 0)
        return false;
    auto r = findRegion(regionId);
    return r !is null && r.addMember(currentHeap());
}

/// Remove the calling thread from `regionId`. Any region pointers it still
/// holds no longer keep their blocks alive.
extern (C) bool _d_tgc_region_detach(uint regionId) nothrow @nogc
{
    if (tlsInFinalizerDepth > 0)
        return false;
    auto r = findRegion(regionId);
    auto h = tlsHeap;
    if (r is null || h is null || !h.inRegion(r))
        return false;
    return leaveRegion(h, r);
}

/// Whether the calling thread is a member of `regionId`.
extern (C) bool _d_tgc_region_is_attached(uint regionId) nothrow @nogc
{
    auto r = findRegion(regionId);
    auto h = tlsHeap;
    if (r is null || h is null)
        return false;
    return h.inRegion(r);
}

/// Collect `regionId`, parking only its member threads.
extern (C) bool _d_tgc_region_collect(uint regionId) nothrow
{
    if (tlsInFinalizerDepth > 0)
        return false;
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
    if (tlsInFinalizerDepth > 0)
        onInvalidMemoryOperationError();
    auto r = findRegion(regionId);
    auto h = currentHeap();
    if (r is null || !size || tgcInstance is null || !h.inRegion(r))
        return null;
    return tgcInstance.allocObject(h, r, size, bits, null, false);
}

/// Route every GC allocation of the calling thread into `regionId`
/// (joining it if needed) until `_d_tgc_region_leave`. Returns the
/// previous target (0 = private heap), or uint.max on failure.
extern (C) uint _d_tgc_region_enter(uint regionId) nothrow @nogc
{
    if (tlsInFinalizerDepth > 0)
        return uint.max;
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
    h.redirect = (r !is null && h.inRegion(r)) ? r : null;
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
    if (tlsInFinalizerDepth > 0 && !r.lock.heldByMe())
        return false;
    r.lock.lock();
    scope (exit) r.lock.unlock();
    out_.usedBytes = r.heap.usedBytes;
    out_.mappedBytes = r.heap.poolPages * PAGESIZE;
    out_.members = r.members.len;
    out_.collections = r.heap.numCollections;
    out_.lastPauseNs = r.lastPauseNs;
    out_.maxPauseNs = r.maxPauseNs;
    return true;
}
