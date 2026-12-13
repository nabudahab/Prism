"""Bind the optional cache observer to each allocating channel in a profiled simulation."""
import json
from pathlib import Path

from scripts.build import dcache, manifests, microarchitecture

ROOT = Path(__file__).resolve().parents[2]
SOURCE = ROOT / 'verification/cache'


def probe(layout, directory, enabled):
    """Return extra compiler arguments and all inputs used for model reuse."""
    if not enabled:
        return [], []
    slots = []
    tiles = layout.tiles if layout.multitile else [layout] * layout.config.get('num_tiles', 1)
    for hart, tile in enumerate(tiles):
        instance = f'cluster.tile_{hart}.implementation' if layout.multitile else f'harts[{hart}].tile'
        for channel, (path, _, component) in tile.cache_components.items():
            if not component.get('capabilities', {}).get('allocates_lines', True):
                continue
            geometry = dcache.geometry(microarchitecture.resolve(component, path), path, channel)
            if not geometry or None in geometry:
                raise ValueError(f'{path}: CACHE_OPT needs index width, ways and line bytes')
            index, ways, line_bytes = geometry
            slots.extend([f'if (PERFORMANCE_PROFILE) begin : cache_{hart}_{channel}',
                          f'    localparam int CACHE_HART = {hart};',
                          f'    localparam int CACHE_CHANNEL = {int(channel == "data")};',
                          f'    localparam int CACHE_SETS = {1 << index};',
                          f'    localparam int CACHE_WAYS = {ways};',
                          f'    localparam int CACHE_LINE_BYTES = {line_bytes};',
                          f'`define PRISM_CACHE_TILE `PRISM_PROFILE_DUT.CPU.{instance}',
                          '`include "system_tb_cache_probe.svh"',
                          '`undef PRISM_CACHE_TILE',
                          'end'])
    if not slots:
        raise ValueError('CACHE_OPT requires at least one allocating cache')
    bindings = directory / 'cache_probe_slots.svh'
    manifests.write_changed(bindings, '\n'.join(slots) + '\n')
    sources = [SOURCE / name for name in ('cache_probe_dpi.cpp', 'cache_trace.cpp', 'belady_opt.cpp')]
    flags = ['-DPRISM_CACHE_OPT', '-I' + str(directory), *map(str, sources)]
    return flags, [Path(__file__), bindings, *sources, SOURCE / 'cache_trace.hpp', SOURCE / 'belady_opt.hpp']


def results(path):
    """Report the gap on the full simulation stream, separately from region counters."""
    rows = json.loads(path.read_text())
    for row in rows:
        label = f'Hart {row["hart"]} {row["channel"]} cache'
        if row['status'] == 'unavailable':
            print(f'{label}: OPT unavailable (trace and analysis hooks required)')
            continue
        accesses, misses, optimum = (row[key] for key in ('accesses', 'misses', 'optimal_misses'))
        if (row['status'] != 'complete' or any(type(n) is not int for n in (accesses, misses, optimum))
                or not 0 <= optimum <= misses <= accesses):
            raise ValueError(f'{label}: invalid OPT counts')
        row.update(hits=accesses - misses, avoidable_misses=misses - optimum,
                   hit_rate=1 - misses / accesses if accesses else None,
                   optimal_hit_rate=1 - optimum / accesses if accesses else None,
                   miss_reduction=(misses - optimum) / misses if misses else None)
        print(f'{label}: {misses} misses, {optimum} optimal, {misses - optimum} avoidable')
    return {'scope': 'full_simulation', 'caches': rows}
