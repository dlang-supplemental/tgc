/**
 * `std.concurrency` helpers for `tgc` shared regions.
 *
 * Under `tgc`, a message's list node and payload are allocated by the
 * sender but read by the receiver, so they must live in a region that both
 * joined. `std.concurrency` also recycles message nodes through one
 * process-wide free list, so a node freed by one thread is reused by any
 * other. Therefore every thread that sends messages must allocate them in
 * the *same* region: `messagingRegion()`.
 *
 * ---
 * auto tid = spawnMessaging(&worker);   // worker joins messagingRegion()
 * {
 *     auto s = enterMessaging();         // owner sends from inside it
 *     tid.send(42);
 *     auto reply = receiveOnly!string();
 * }
 * ---
 *
 * Collecting the messaging region parks the threads that joined it, so keep
 * latency-critical threads out of it; a thread that has not joined must not
 * send or receive `std.concurrency` messages.
 *
 * Copyright: Copyright dlang-supplemental contributors 2026.
 * License:   $(HTTP www.boost.org/LICENSE_1_0.txt, Boost License 1.0).
 */
module tgc.concurrency;

import core.atomic : atomicLoad, cas;
import std.concurrency : spawn, Tid;
import tgc.region : Region, RegionScope;

private shared uint messagingId;

/**
 * The process-wide region for `std.concurrency` traffic, created on first
 * use. The calling thread joins it.
 */
Region messagingRegion() nothrow
{
    auto id = atomicLoad(messagingId);
    if (id == 0)
    {
        auto r = Region.create();
        if (!r.valid)
            return r; // tgc not active: inert
        // Lose the race gracefully: the extra region simply stays unused.
        if (!cas(&messagingId, 0u, r.id))
            id = atomicLoad(messagingId);
        else
            id = r.id;
    }
    auto r = Region(id);
    r.attach();
    return r;
}

/// Route the calling thread's allocations (messages it sends included) into
/// `messagingRegion()` until the returned scope ends.
RegionScope enterMessaging() nothrow
{
    return messagingRegion().enter();
}

/**
 * `spawn(fn, args)` on a thread that joins `region` and routes all of its
 * allocations (messages it sends included, also the ones sent while it
 * exits) into it. The calling thread joins `region` too.
 */
Tid spawnInRegion(F, T...)(Region region, F fn, T args)
{
    // Enter `region` while calling `std.concurrency.spawn` so the child's
    // MessageBox (plus its Mutex/Condition), the caller's lazy `thisTid`
    // MessageBox, the thread closure, and the Thread object are all allocated
    // in `region` rather than on the caller's private heap.
    auto s = region.enter();
    return spawn(&regionEntry!(F, T), region.id, fn, args);
}

/// `spawnInRegion(messagingRegion(), fn, args)`.
Tid spawnMessaging(F, T...)(F fn, T args)
{
    return spawnInRegion(messagingRegion(), fn, args);
}

private void regionEntry(F, T...)(uint regionId, F fn, T args)
{
    Region(regionId).useAsDefault();
    fn(args);
}
