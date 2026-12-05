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

private shared bool tgcProbed;

/**
 * Returns true when `tgc` is the collector the runtime is using (selected by
 * `Tgc_default` or `--DRT-gcopt=gc:tgc`).
 *
 * The runtime creates its collector lazily, so the first call makes one tiny
 * allocation if no collector has been created yet; later calls only query.
 */
bool tgcActive() nothrow
{
    import core.atomic : atomicLoad, cas;
    import core.memory : GC;

    if (tgc_isActive())
        return true;
    if (!atomicLoad(tgcProbed) && cas(&tgcProbed, false, true))
        GC.free(GC.malloc(1));
    return tgc_isActive();
}
