/**
 * Partitioned shared regions for `tgc`.
 *
 * A region is a heap shared by an explicit set of member threads. Threads
 * that depend on the same data join the same region; collecting it parks
 * only those members. Threads that are not members (for example a UI
 * thread) are never paused by it, and their private heaps never are either.
 *
 * ---
 * auto frames = Region.create();
 * frames.attach();                     // on every thread that uses the data
 * auto buf = frames.make!(ubyte[])(4096);
 * {
 *     auto s = frames.enter();         // route every `new` into the region
 *     queue ~= new Frame(buf);
 * }
 * frames.collect();                    // parks members only
 * ---
 *
 * Rules:
 *   - Only members' registers, stacks, TLS and private heaps (plus global
 *     roots and static data) keep region blocks alive. A thread must attach
 *     before it holds region pointers, and stay attached while it does.
 *   - Region blocks keep other blocks of the same region alive. They do not
 *     keep a thread's private blocks alive; build shared data inside
 *     `enter()` (or with `make` / `dup`) so all of it lives in the region.
 *   - A thread leaves all its regions when it exits; its region blocks stay
 *     alive while another member still references them.
 *
 * When `tgc` is not the active collector, a `Region` is inert: `create`
 * returns an invalid region, `make` and `dup` use the normal GC heap, and
 * `collect` runs `GC.collect`.
 *
 * Copyright: Copyright dlang-supplemental contributors 2026.
 * License:   $(HTTP www.boost.org/LICENSE_1_0.txt, Boost License 1.0).
 */
module tgc.region;

import core.internal.gc.impl.tgc.gc : tgc_isActive, TgcRegionStats,
    _d_tgc_region_create, _d_tgc_region_attach, _d_tgc_region_detach,
    _d_tgc_region_is_attached, _d_tgc_region_collect, _d_tgc_region_malloc,
    _d_tgc_region_enter, _d_tgc_region_leave, _d_tgc_region_of, _d_tgc_region_stats;
import core.time : Duration, dur;

/// Snapshot of a region's counters.
struct RegionStats
{
    size_t usedBytes;    /// bytes in live (or not yet swept) region blocks
    size_t mappedBytes;  /// bytes of OS memory mapped for the region
    size_t members;      /// member threads
    size_t collections;  /// region collections so far
    Duration lastPause;  /// how long members were parked by the last collection
    Duration maxPause;   /// longest member pause so far
}

/// Handle to a partitioned shared region (a plain id; copy it freely).
struct Region
{
    /// Region id; 0 means invalid (or `tgc` is not active).
    uint id;

    /// Create a region. Returns an invalid region when `tgc` is not active.
    static Region create() nothrow
    {
        if (!activeTgc())
            return Region.init;
        return Region(_d_tgc_region_create());
    }

    /// True when this handle names a region of the active `tgc` collector.
    bool valid() const nothrow @nogc
    {
        return id != 0;
    }

    /// Join the region from the calling thread (idempotent).
    bool attach() nothrow @nogc
    {
        return valid && _d_tgc_region_attach(id);
    }

    /// Leave the region. Region pointers this thread still holds stop
    /// keeping their blocks alive.
    bool detach() nothrow @nogc
    {
        return valid && _d_tgc_region_detach(id);
    }

    /// Whether the calling thread is a member.
    bool isAttached() const nothrow @nogc
    {
        return valid && _d_tgc_region_is_attached(id);
    }

    /// Collect the region, parking only its member threads.
    void collect() nothrow
    {
        if (valid)
            _d_tgc_region_collect(id);
        else
        {
            import core.memory : GC;
            GC.collect();
        }
    }

    /// Raw allocation in the region, like `GC.malloc` (no finalizer). The
    /// calling thread must be a member; returns null otherwise.
    void* malloc(size_t size, uint bits = 0) nothrow
    {
        if (!valid)
        {
            import core.memory : GC;
            return GC.malloc(size, bits);
        }
        return _d_tgc_region_malloc(id, size, bits);
    }

    /**
     * Route every GC allocation of the calling thread into this region until
     * the returned scope ends (joining the region if needed). Scopes nest.
     */
    RegionScope enter() nothrow @nogc
    {
        RegionScope s;
        if (valid)
        {
            const prev = _d_tgc_region_enter(id);
            if (prev != uint.max)
                s.prev = prev;
        }
        return s;
    }

    /**
     * Join the region and route all of the calling thread's allocations into
     * it for the rest of the thread's life (including what runs after the
     * thread function returns, such as `std.concurrency` exit messages).
     */
    bool useAsDefault() nothrow @nogc
    {
        return valid && _d_tgc_region_enter(id) != uint.max;
    }

    /// `new T(args)` inside the region (classes, structs, arrays).
    auto make(T, Args...)(auto ref Args args)
    {
        auto s = enter();
        import core.lifetime : forward;
        return new T(forward!args);
    }

    /// Copy `src` into a new mutable region array.
    auto dup(T)(scope const(T)[] src)
    {
        auto s = enter();
        return src.dup;
    }

    /// Copy `src` into a new immutable region array.
    auto idup(T)(scope const(T)[] src)
    {
        auto s = enter();
        return src.idup;
    }

    /// Whether `p` points into a block of this region.
    bool owns(const void* p) const nothrow @nogc
    {
        return valid && _d_tgc_region_of(p) == id;
    }

    /// Counters for this region.
    RegionStats stats() const nothrow @nogc
    {
        RegionStats r;
        TgcRegionStats s;
        if (valid && _d_tgc_region_stats(id, &s))
        {
            r.usedBytes = s.usedBytes;
            r.mappedBytes = s.mappedBytes;
            r.members = s.members;
            r.collections = s.collections;
            r.lastPause = dur!"nsecs"(s.lastPauseNs);
            r.maxPause = dur!"nsecs"(s.maxPauseNs);
        }
        return r;
    }
}

/// Id of the region owning `p`, or 0 for private-heap and non-GC memory.
uint regionOf(const void* p) nothrow @nogc
{
    return _d_tgc_region_of(p); // 0 when tgc is not active (no pools)
}

/// RAII result of `Region.enter`; restores the previous allocation target.
struct RegionScope
{
    private uint prev = uint.max;

    @disable this(this);

    ~this() nothrow @nogc
    {
        if (prev != uint.max)
            _d_tgc_region_leave(prev);
        prev = uint.max;
    }
}

private bool activeTgc() nothrow
{
    import tgc.gcobj : tgcActive;
    return tgcActive();
}
