/**
 * Registers the `tgc` GC factory at load time.
 * With version `Tgc_default`, selects thread-local GC via embedded rt_options.
 */
module tgc.gcobj;

import core.internal.gc.impl.tgc.gc;

version (Tgc_default)
{
    extern (C) __gshared string[] rt_options = [ "gcopt=gc:tgc" ];
}

private shared ubyte tgcProbeState; // 0 = unprobed, 1 = probing, 2 = done

/**
 * Returns true when `tgc` is the collector the runtime is using (selected by
 * `Tgc_default` or `--DRT-gcopt=gc:tgc`).
 *
 * The runtime creates its collector lazily, so the first call makes one tiny
 * allocation if no collector has been created yet; later calls only query.
 */
bool tgcActive() nothrow
{
    import core.atomic : atomicLoad, atomicStore, cas, MemoryOrder;
    import core.memory : GC;
    import core.thread.osthread : Thread;

    if (tgc_isActive())
        return true;
    if (atomicLoad!(MemoryOrder.acq)(tgcProbeState) == 2)
        return tgc_isActive();
    if (GC.inFinalizer())
        return tgc_isActive();
    if (cas(&tgcProbeState, cast(ubyte) 0, cast(ubyte) 1))
    {
        scope (exit) atomicStore!(MemoryOrder.rel)(tgcProbeState, cast(ubyte) 2);
        GC.free(GC.malloc(1));
    }
    else
    {
        while (atomicLoad!(MemoryOrder.acq)(tgcProbeState) == 1)
            Thread.yield();
    }
    return tgc_isActive();
}
