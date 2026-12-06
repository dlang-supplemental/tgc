/**
 * OS-backed pools, size classes, and non-GC containers for `tgc`.
 *
 * Every byte `tgc` hands out lives in a pool mapped straight from the OS
 * (`mmap` on POSIX, `VirtualAlloc` on Windows via druntime's
 * `core.internal.gc.os`). There is no per-object `malloc`.
 *
 * A pool is a run of 4 KiB pages. Each page is one of:
 *
 *   - a small-object page holding equal slots of one power-of-two size
 *     class (16 .. 2048 bytes); slots are naturally aligned to their size;
 *   - the head page of a large block (`PG_LARGE`) followed by
 *     continuation pages (`PG_CONT`);
 *   - free (`PG_FREE`).
 *
 * Per-pool metadata lives in a separate OS mapping: a page-kind table, a
 * per-page info word (large run length / continuation offset), one
 * attribute byte per 16-byte granule (only the byte at a block's base is
 * used), and a mark bitmap with one bit per granule.
 *
 * Copyright: Copyright dlang-supplemental contributors 2026.
 * License:   $(HTTP www.boost.org/LICENSE_1_0.txt, Boost License 1.0).
 */
module core.internal.gc.impl.tgc.pool;

import core.atomic : atomicLoad, atomicStore, MemoryOrder;
import core.checkedint : addu, mulu;
import core.internal.gc.os : os_mem_map, os_mem_unmap;
import core.stdc.string : memcpy, memmove, memset;
static import core.memory;

package(core.internal.gc.impl.tgc):

extern (C) noreturn onOutOfMemoryError(void* pretend_sideffect = null, string file = __FILE__, size_t line = __LINE__) @trusted pure nothrow @nogc;

enum size_t PAGESIZE = 4096;
enum size_t PAGE_SHIFT = 12;
enum size_t GRAN = 16;
enum size_t GRAN_SHIFT = 4;
enum size_t GRANS_PER_PAGE = PAGESIZE / GRAN;
enum uint NBINS = 8;
enum size_t MAX_SMALL = 2048;

/// Default pool size in pages (1 MiB on 64-bit, 256 KiB on 32-bit).
enum size_t POOL_MIN_PAGES = (void*).sizeof == 8 ? 256 : 64;
/// Upper bound for a regular (shared-by-many-blocks) pool.
enum size_t POOL_MAX_PAGES = (void*).sizeof == 8 ? 8192 : 1024;

immutable size_t[NBINS] binSize = [16, 32, 64, 128, 256, 512, 1024, 2048];
immutable ubyte[NBINS] binShift = [4, 5, 6, 7, 8, 9, 10, 11];

/// Maps `(size - 1) >> 4` (size 1 .. 2048) to a bin index.
immutable ubyte[MAX_SMALL / GRAN] binOfGran = () {
    ubyte[MAX_SMALL / GRAN] t;
    foreach (i; 0 .. t.length)
    {
        size_t sz = (i + 1) * GRAN;
        ubyte b = 0;
        while ([16, 32, 64, 128, 256, 512, 1024, 2048][b] < sz)
            b++;
        t[i] = b;
    }
    return t;
}();

enum ubyte PG_FREE = 0xFF;
enum ubyte PG_LARGE = 0xFE;
enum ubyte PG_CONT = 0xFD;

/// Attribute word layout: mirrors `BlkAttr` flags (including `ALIGNMENT_MASK`
/// on DMD 2.114+) plus the high `A_ALLOC` occupancy bit.
static if (__traits(hasMember, core.memory.GC.BlkAttr, "ALIGNMENT_MASK"))
{
    static if ((core.memory.GC.BlkAttr.ALIGNMENT_MASK & ~0x7FFFu) == 0)
    {
        alias AttrWord = ushort;
        enum AttrWord A_ALLOC = 0x8000;
        enum AttrWord A_MASK = cast(AttrWord)(0x3Fu | core.memory.GC.BlkAttr.ALIGNMENT_MASK);
    }
    else
    {
        alias AttrWord = uint;
        enum AttrWord A_ALLOC = 0x8000_0000u;
        enum AttrWord A_MASK = 0x3Fu | core.memory.GC.BlkAttr.ALIGNMENT_MASK;
    }
}
else
{
    alias AttrWord = ubyte;
    enum AttrWord A_ALLOC = 0x80;
    enum AttrWord A_MASK = 0x3F;
}

pragma(inline, true)
bool roundUpPagesChecked(size_t n, out size_t res) nothrow @nogc pure
{
    if (n > size_t.max - (PAGESIZE - 1))
        return false;
    res = (n + PAGESIZE - 1) & ~(PAGESIZE - 1);
    return true;
}

pragma(inline, true)
size_t roundUpPages(size_t n) nothrow @nogc
{
    size_t res = void;
    if (!roundUpPagesChecked(n, res))
        onOutOfMemoryError();
    return res;
}

void* osAlloc(size_t n) nothrow @nogc
{
    auto p = os_mem_map(n);
    if (p is null)
        onOutOfMemoryError();
    return p;
}

void osFree(void* p, size_t n) nothrow @nogc
{
    if (p)
        os_mem_unmap(p, n);
}

/// Growable array backed by OS pages (never the GC, never `malloc`).
struct OsVec(T)
{
    T* ptr;
    size_t len;
    size_t cap;

    bool tryGrow(size_t want) nothrow @nogc
    {
        size_t ncap = cap ? cap : (PAGESIZE / T.sizeof > 0 ? PAGESIZE / T.sizeof : 1);
        if (cap)
        {
            if (ncap > size_t.max / 2)
                return false;
            ncap *= 2;
        }
        while (ncap < want)
        {
            if (ncap > size_t.max / 2)
                return false;
            ncap *= 2;
        }
        bool overflow;
        const rawBytes = mulu(ncap, T.sizeof, overflow);
        size_t bytes = void;
        if (overflow || !roundUpPagesChecked(rawBytes, bytes))
            return false;
        ncap = bytes / T.sizeof;
        auto np = cast(T*) os_mem_map(bytes);
        if (np is null)
            return false;
        if (ptr)
        {
            memcpy(np, ptr, len * T.sizeof);
            osFree(ptr, roundUpPages(cap * T.sizeof));
        }
        ptr = np;
        cap = ncap;
        return true;
    }

    void grow(size_t want) nothrow @nogc
    {
        if (!tryGrow(want))
            onOutOfMemoryError();
    }

    pragma(inline, true)
    bool tryPush(T v) nothrow @nogc
    {
        if (len == cap && !tryGrow(len + 1))
            return false;
        ptr[len++] = v;
        return true;
    }

    pragma(inline, true)
    void push(T v) nothrow @nogc
    {
        if (len == cap)
            grow(len + 1);
        ptr[len++] = v;
    }

    pragma(inline, true)
    T pop() nothrow @nogc
    {
        return ptr[--len];
    }

    void insertAt(size_t i, T v) nothrow @nogc
    {
        if (len == cap)
            grow(len + 1);
        memmove(ptr + i + 1, ptr + i, (len - i) * T.sizeof);
        ptr[i] = v;
        len++;
    }

    void removeAt(size_t i) nothrow @nogc
    {
        memmove(ptr + i, ptr + i + 1, (len - i - 1) * T.sizeof);
        len--;
    }

    void release() nothrow @nogc
    {
        if (ptr)
            osFree(ptr, roundUpPages(cap * T.sizeof));
        ptr = null;
        len = cap = 0;
    }
}

struct Pool
{
    void* base;
    void* top;
    size_t npages;
    void* heap;        /// owning ThreadHeap*
    ubyte* kind;       /// [npages] bin index, PG_LARGE, PG_CONT or PG_FREE
    uint* info;        /// [npages] large head: run length; continuation: offset to head
    ubyte* listed;     /// [npages] small page is on its bin's partial list
    ubyte* hasFinal;   /// [npages] page may contain FINALIZE blocks
    AttrWord* attr;    /// [npages * 256] attribute word per granule (block base only)
    size_t* mark;      /// [npages * 256 bits] mark bit per granule
    size_t freePages;
    size_t searchHint;
    size_t metaBytes;
    size_t poolBytes;
    bool dedicated;    /// sized for one large block; unmapped when that block dies
    size_t headPage;   /// dedicated pools: page of that block's head (0 unless over-aligned)

    static Pool* create(size_t npages, bool dedicated) nothrow @nogc
    {
        bool overflow;
        const poolBytes = mulu(npages, PAGESIZE, overflow);
        if (overflow || npages == 0)
            onOutOfMemoryError();

        size_t off = (Pool.sizeof + 15) & ~cast(size_t) 15;
        const kindOff = off; off = addu(off, npages, overflow);
        off = (off + 3) & ~cast(size_t) 3;
        const infoBytes = mulu(npages, uint.sizeof, overflow);
        const infoOff = off; off = addu(off, infoBytes, overflow);
        const listedOff = off; off = addu(off, npages, overflow);
        const finalOff = off; off = addu(off, npages, overflow);
        off = (off + AttrWord.alignof - 1) & ~(AttrWord.alignof - 1);
        const attrBytes = mulu(mulu(npages, GRANS_PER_PAGE, overflow), AttrWord.sizeof, overflow);
        const attrOff = off; off = addu(off, attrBytes, overflow);
        off = (off + size_t.sizeof - 1) & ~(size_t.sizeof - 1);
        const markBytes = mulu(npages, GRANS_PER_PAGE / 8, overflow);
        const markOff = off; off = addu(off, markBytes, overflow);
        size_t metaBytes = void;
        if (overflow || !roundUpPagesChecked(off, metaBytes))
            onOutOfMemoryError();

        auto meta = cast(ubyte*) osAlloc(metaBytes);
        auto basePtr = os_mem_map(poolBytes);
        if (basePtr is null)
        {
            osFree(meta, metaBytes);
            onOutOfMemoryError();
        }
        auto pool = cast(Pool*) meta;
        pool.metaBytes = metaBytes;
        pool.poolBytes = poolBytes;
        pool.base = basePtr;
        pool.top = basePtr + poolBytes;
        pool.npages = npages;
        pool.kind = meta + kindOff;
        pool.info = cast(uint*)(meta + infoOff);
        pool.listed = meta + listedOff;
        pool.hasFinal = meta + finalOff;
        pool.attr = cast(AttrWord*)(meta + attrOff);
        pool.mark = cast(size_t*)(meta + markOff);
        memset(pool.kind, PG_FREE, npages);
        pool.freePages = npages;
        pool.dedicated = dedicated;
        return pool;
    }

    void destroy() nothrow @nogc
    {
        osFree(base, poolBytes);
        osFree(&this, metaBytes);
    }

    pragma(inline, true)
    size_t markWords() const nothrow @nogc
    {
        return npages * GRANS_PER_PAGE / (8 * size_t.sizeof);
    }

    void clearMarks() nothrow @nogc
    {
        memset(mark, 0, npages * GRANS_PER_PAGE / 8);
    }

    /// Returns true if the bit was already set.
    pragma(inline, true)
    bool testSetMark(size_t gran) nothrow @nogc
    {
        enum bits = 8 * size_t.sizeof;
        auto w = mark + gran / bits;
        const m = cast(size_t) 1 << (gran % bits);
        if (*w & m)
            return true;
        *w |= m;
        return false;
    }

    pragma(inline, true)
    bool isMarked(size_t gran) const nothrow @nogc
    {
        enum bits = 8 * size_t.sizeof;
        return (mark[gran / bits] & (cast(size_t) 1 << (gran % bits))) != 0;
    }

    /// Find `n` contiguous free pages; returns npages when none.
    size_t findFreeRun(size_t n) nothrow @nogc
    {
        if (freePages < n)
            return npages;
        if (n == 1)
        {
            foreach (i; searchHint .. npages)
                if (kind[i] == PG_FREE)
                {
                    searchHint = i + 1;
                    return i;
                }
            foreach (i; 0 .. searchHint)
                if (kind[i] == PG_FREE)
                {
                    searchHint = i + 1;
                    return i;
                }
            return npages;
        }
        size_t run = 0;
        foreach (i; 0 .. npages)
        {
            if (kind[i] == PG_FREE)
            {
                if (++run == n)
                    return i + 1 - n;
            }
            else
                run = 0;
        }
        return npages;
    }

    /// Resolve `p` (known to be inside this pool) to its block.
    /// Returns false when `p` is in a free page or a free slot.
    pragma(inline, true)
    bool locate(const void* p, out void* blkBase, out size_t blkSize, out size_t gran, out size_t headPage) nothrow @nogc
    {
        const off = cast(size_t)(p - base);
        size_t pg = off >> PAGE_SHIFT;
        const k = kind[pg];
        if (k < NBINS)
        {
            const sh = binShift[k];
            const boff = (off >> sh) << sh;
            gran = boff >> GRAN_SHIFT;
            if (!(attr[gran] & A_ALLOC))
                return false;
            blkBase = base + boff;
            blkSize = cast(size_t) 1 << sh;
            headPage = pg;
            return true;
        }
        if (k == PG_FREE)
            return false;
        if (k == PG_CONT)
            pg -= info[pg];
        gran = pg * GRANS_PER_PAGE;
        if (!(attr[gran] & A_ALLOC))
            return false;
        blkBase = base + pg * PAGESIZE;
        blkSize = cast(size_t) info[pg] * PAGESIZE;
        headPage = pg;
        return true;
    }

    /// Cross-thread safe version of `locate` for foreign private pools whose
    /// owner may be concurrently allocating or releasing blocks. Uses acquire
    /// loads and validates page-table invariants against publish/unpublish
    /// ordering (`attr` set last on alloc, cleared first on release).
    bool locateConcurrent(const void* p, out void* blkBase, out size_t blkSize, out size_t gran, out size_t headPage, out AttrWord outAttr) nothrow @nogc
    {
        const off = cast(size_t)(p - base);
        const origPg = off >> PAGE_SHIFT;
        if (origPg >= npages)
            return false;
        const k = atomicLoad!(MemoryOrder.acq)(*cast(shared(ubyte)*) &kind[origPg]);
        if (k < NBINS)
        {
            const sh = binShift[k];
            const boff = (off >> sh) << sh;
            gran = boff >> GRAN_SHIFT;
            const a = atomicLoad!(MemoryOrder.acq)(*cast(shared(AttrWord)*) &attr[gran]);
            if (!(a & A_ALLOC))
                return false;
            // Re-verify page kind in case the page was swept and reused.
            if (atomicLoad!(MemoryOrder.acq)(*cast(shared(ubyte)*) &kind[origPg]) != k)
                return false;
            blkBase = base + boff;
            blkSize = cast(size_t) 1 << sh;
            headPage = origPg;
            outAttr = a;
            return true;
        }
        if (k == PG_FREE)
            return false;
        size_t pg = origPg;
        if (k == PG_CONT)
        {
            const delta = atomicLoad!(MemoryOrder.acq)(*cast(shared(uint)*) &info[origPg]);
            if (delta == 0 || delta > origPg)
                return false;
            pg = origPg - delta;
        }
        if (atomicLoad!(MemoryOrder.acq)(*cast(shared(ubyte)*) &kind[pg]) != PG_LARGE)
            return false;
        gran = pg * GRANS_PER_PAGE;
        const a = atomicLoad!(MemoryOrder.acq)(*cast(shared(AttrWord)*) &attr[gran]);
        if (!(a & A_ALLOC))
            return false;
        const n = atomicLoad!(MemoryOrder.acq)(*cast(shared(uint)*) &info[pg]);
        if (n == 0 || pg + n > npages || origPg >= pg + n)
            return false;
        // Confirm block stayed allocated while reading `info[pg]`.
        const a2 = atomicLoad!(MemoryOrder.acq)(*cast(shared(AttrWord)*) &attr[gran]);
        if (!(a2 & A_ALLOC))
            return false;
        blkBase = base + pg * PAGESIZE;
        blkSize = cast(size_t) n * PAGESIZE;
        headPage = pg;
        outAttr = a2;
        return true;
    }

    pragma(inline, true)
    void storeAttr(size_t gran, AttrWord v) nothrow @nogc
    {
        atomicStore!(MemoryOrder.rel)(*cast(shared(AttrWord)*) &attr[gran], v);
    }

    pragma(inline, true)
    AttrWord loadAttr(size_t gran) const nothrow @nogc
    {
        return atomicLoad!(MemoryOrder.acq)(*cast(shared(AttrWord)*) &attr[gran]);
    }

    pragma(inline, true)
    void storeKind(size_t pg, ubyte k) nothrow @nogc
    {
        atomicStore!(MemoryOrder.rel)(*cast(shared(ubyte)*) &kind[pg], k);
    }

    pragma(inline, true)
    ubyte loadKind(size_t pg) const nothrow @nogc
    {
        return atomicLoad!(MemoryOrder.acq)(*cast(shared(ubyte)*) &kind[pg]);
    }

    pragma(inline, true)
    void storeInfo(size_t pg, uint v) nothrow @nogc
    {
        atomicStore!(MemoryOrder.rel)(*cast(shared(uint)*) &info[pg], v);
    }

    pragma(inline, true)
    void storeInfoRaw(size_t pg, uint v) nothrow @nogc
    {
        atomicStore!(MemoryOrder.raw)(*cast(shared(uint)*) &info[pg], v);
    }

    pragma(inline, true)
    uint loadInfo(size_t pg) const nothrow @nogc
    {
        return atomicLoad!(MemoryOrder.acq)(*cast(shared(uint)*) &info[pg]);
    }

    pragma(inline, true)
    void storeHasFinal(size_t pg, ubyte v) nothrow @nogc
    {
        atomicStore!(MemoryOrder.rel)(*cast(shared(ubyte)*) &hasFinal[pg], v);
    }

    pragma(inline, true)
    ubyte loadHasFinal(size_t pg) const nothrow @nogc
    {
        return atomicLoad!(MemoryOrder.acq)(*cast(shared(ubyte)*) &hasFinal[pg]);
    }
}

/// Sorted (by base address) set of pools with O(log n) lookup.
struct PoolIndex
{
    OsVec!(Pool*) pools;
    void* minAddr;
    void* maxAddr;

    void insert(Pool* p) nothrow @nogc
    {
        size_t lo = 0, hi = pools.len;
        while (lo < hi)
        {
            const mid = (lo + hi) / 2;
            if (pools.ptr[mid].base < p.base)
                lo = mid + 1;
            else
                hi = mid;
        }
        pools.insertAt(lo, p);
        recomputeBounds();
    }

    void remove(Pool* p) nothrow @nogc
    {
        foreach (i; 0 .. pools.len)
            if (pools.ptr[i] is p)
            {
                pools.removeAt(i);
                break;
            }
        recomputeBounds();
    }

    void recomputeBounds() nothrow @nogc
    {
        if (pools.len == 0)
        {
            minAddr = maxAddr = null;
            return;
        }
        minAddr = pools.ptr[0].base;
        maxAddr = pools.ptr[pools.len - 1].top;
    }

    pragma(inline, true)
    Pool* find(const void* p) nothrow @nogc
    {
        if (p < minAddr || p >= maxAddr)
            return null;
        size_t lo = 0, hi = pools.len;
        while (lo < hi)
        {
            const mid = (lo + hi) / 2;
            auto pl = pools.ptr[mid];
            if (p < pl.base)
                hi = mid;
            else if (p >= pl.top)
                lo = mid + 1;
            else
                return pl;
        }
        return null;
    }
}
