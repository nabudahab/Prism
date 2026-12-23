#!/bin/sh
# Run one compiler command of a Verilator model build through ccache, as
# Verilator's OBJCACHE.
#
# Each model precompiles its common header twice, into files of about 70 MB
# that GCC rebuilds in seconds and writes differently each time. This builds
# them without ccache, so they do not fill the cache, and writes the command
# and the preprocessed header beside each. With CCACHE_PCH_EXTSUM set, ccache
# identifies the precompiled header by that .sum file, so the same header
# matches in every build.

# Run the compiler command as a preprocessor that writes to standard output and
# keeps the #define lines, which the precompiled header also holds.
preprocess() {
    for word; do
        shift
        case $word in
            -MMD | -o | "$output") ;;
            *) set -- "$@" "$word" ;;
        esac
    done
    "$@" -E -dD
}

case " $* " in
    *" c++-header "*)
        for output; do :; done
        { echo "$*" && preprocess "$@"; } > "$output.sum" || exit
        exec "$@"
        ;;

    *)
        exec ccache "$@"
        ;;
esac
