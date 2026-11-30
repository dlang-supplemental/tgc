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

/**
 * Returns true when `tgc` is the collector the runtime is using (selected by
 * `Tgc_default` or `--DRT-gcopt=gc:tgc`).
 */
bool tgcActive() nothrow @nogc
{
    return tgc_isActive();
}
