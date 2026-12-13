"""Prepare a passive profile capture and publish its workload and configuration."""
import hashlib
import json
from pathlib import Path

from scripts.build import cache_analysis, microarchitecture

SCHEMA_VERSION = 2
TRACE_HEADER = 'cycle,fetch_pc,retire_pc,primary,active,downstream,same_cycle,origin_stage,origin_cycle'


def validate_options(enabled, trace_cycles, cache_opt=False):
    if cache_opt and not enabled:
        raise ValueError('CACHE_OPT needs PROFILE=1')
    if trace_cycles is not None and (not enabled or type(trace_cycles) is not int or
                                     not 0 < trace_cycles < 2**31):
        raise ValueError('PROFILE_TRACE needs PROFILE=1 and a cycle limit between 1 and 2147483647')


def require_probe(layout):
    first = layout.tiles[0] if layout.multitile else layout
    if first.core.get('capabilities', {}).get('performance_profile') is not True:
        raise ValueError('PROFILE=1 requires a performance probe on hart 0')


def probe_bindings(tiles, array):
    """Bind each slot to its own probe files and simulation package after tile isolation."""
    from scripts.build.tiles import integration_defines

    def include(tile, name):
        for directory in tile.include_dirs:
            path = directory / name
            if path.is_file():
                return f'"{path}"'
        raise ValueError(f'{tile.tile_path}: missing {name} in the tile include path')

    lines = []
    for hart, tile in enumerate(tiles):
        if not tile.core.get('capabilities', {}).get('performance_profile'):
            lines.append(f"assign profile_published[{hart}] = 1'b1;")
            continue
        instance = f'cluster.tile_{hart}.implementation' if array else f'harts[{hart}].tile'
        lines.extend([f'if (PERFORMANCE_PROFILE) begin : profile_{hart}',
                      f'`define PRISM_PROFILE_TILE `PRISM_PROFILE_DUT.CPU.{instance}',
                      f'`define PRISM_PROFILE_BUS `PRISM_PROFILE_DUT.CPU.tile_bus[{hart}]',
                      f'`define PRISM_PROFILE_UARCH {getattr(tile, "profile_package", "core_uarch_pkg")}',
                      f'    localparam int PROFILE_HART = {hart};'])
        queue = 'PRISM_PROBE_STORE_QUEUE' in integration_defines(tile)
        if queue:
            lines.extend([f'`define PRISM_PROFILE_CACHE `PRISM_PROFILE_TILE.`PRISM_SLOT{hart}_DCACHE',
                          f'`define PRISM_QUEUE_PROBE {include(tile, "store_queue_performance_probe.svh")}'])
        lines.append(f'`include {include(tile, "core_performance_probe.svh")}')
        if queue:
            lines.extend(['`undef PRISM_QUEUE_PROBE', '`undef PRISM_PROFILE_CACHE'])
        lines.extend(['`undef PRISM_PROFILE_UARCH', '`undef PRISM_PROFILE_BUS', '`undef PRISM_PROFILE_TILE', 'end'])
    return '\n'.join(lines) + '\n'


def reset(output):
    for prefix in ('sample.json', 'cycles.csv'):
        for path in output.glob(prefix + '.hart*'):
            if path.suffix.removeprefix('.hart').isdigit():
                path.unlink()
    for name in ('cache_opt.json', 'sample.json', 'profile.json', 'profile.json.tmp', 'cycles.csv'):
        (output / name).unlink(missing_ok=True)


def capture_args(output, trace_cycles, *, counters=False, cache_opt=False):
    output.mkdir(parents=True, exist_ok=True)
    args = [f'+PERFORMANCE_JSON={output / "sample.json"}']
    if trace_cycles is not None:
        args += [f'+PERFORMANCE_TRACE={output / "cycles.csv"}',
                 f'+PERFORMANCE_TRACE_LIMIT={trace_cycles}']
    if cache_opt:
        args.append(f'+CACHE_OPT_JSON={output / "cache_opt.json"}')
    if counters:
        args.append('+PERFORMANCE_COUNTER')
    return args


def sha256(path):
    with Path(path).open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def configuration(layout, **clocks):
    def component(path, data, settings=None):
        return {'manifest': str(path.relative_to(layout.root) if path.is_relative_to(layout.root) else path),
                'name': data['name'], 'microarchitecture': (microarchitecture.resolve(data, path)
                                                            if settings is None else settings)}

    tiles = layout.tiles if layout.multitile else [layout] * layout.config.get('num_tiles', 1)
    return {
        'name': layout.name,
        'manifest': str(layout.config_path.relative_to(layout.root)
                        if layout.config_path.is_relative_to(layout.root) else layout.config_path),
        'rtl_sha256': layout.digest(),
        'tiles': [{'profile_probe': tile.core.get('capabilities', {}).get('performance_profile', False),
                   'isa': tile.isa, 'compiler_target': tile.software_target['compiler'],
                   'core': component(tile.core_path, tile.core, None if 'microarchitecture_options' in tile.core
                                     else tile.core.get('microarchitecture', {})),
                   'caches': {channel: component(path, data)
                              for channel, (path, _, data) in tile.cache_components.items()}}
                  for tile in tiles],
        'fabric': component(layout.fabric_path, layout.fabric),
        'ram_bytes': layout.memory['ram_bytes'],
        **clocks,
    }


def validate_counts(sample, expected_cycles=None, expected_retiring=None):
    cycles = sample['cycles']
    if cycles <= 0 or sample['last_cycle'] - sample['first_cycle'] + 1 != cycles:
        raise ValueError('Invalid performance cycle boundaries')
    if sum(sample['primary'].values()) != cycles:
        raise ValueError('Primary counts must sum to the measured cycles')
    same_cycle = sample['same_cycle']
    if same_cycle.keys() != sample['primary'].keys() or sum(same_cycle.values()) != cycles:
        raise ValueError('Same-cycle counts must cover the same causes and cycles')
    if same_cycle['retiring'] != sample['primary']['retiring']:
        raise ValueError('Attribution must preserve retirement')
    if not sample['tracks_bubbles'] and same_cycle != sample['primary']:
        raise ValueError('A profile without bubble tags requires same-cycle attribution')
    for field in ('primary', 'same_cycle', 'active', 'downstream'):
        if any(type(value) is not int or not 0 <= value <= cycles for value in sample[field].values()):
            raise ValueError(f'Invalid performance {field} count')
    if any(same_cycle[cause] > count for cause, count in sample['active'].items()):
        raise ValueError('Same-cycle bottlenecks must also be observed causes')
    if not 0 <= sample['overlap_cycles'] <= cycles or not 0 <= sample['trace_cycles'] <= cycles:
        raise ValueError('Invalid overlap or trace cycle count')
    if expected_cycles is not None and cycles != expected_cycles:
        raise ValueError(f'Profile counts {cycles} cycles; benchmark measures {expected_cycles}')
    if expected_retiring is not None and sample['primary']['retiring'] != expected_retiring:
        raise ValueError('Profile retirement count disagrees with the checked benchmark stream')


def validate_trace(path, sample):
    """A bubble may precede the window, but can also block retirement directly."""
    with path.open() as stream:
        if stream.readline().rstrip() != TRACE_HEADER:
            raise ValueError('Invalid performance trace header')
        count = 0
        for count, line in enumerate(stream, start=1):
            cycle, _, pc, primary, active, _, same_cycle, stage, origin = line.rstrip().split(',')
            if int(cycle) != sample['first_cycle'] + count - 1:
                raise ValueError(f'Nonconsecutive performance trace at cycle {cycle}')
            if bool(pc) != (primary == 'retiring') or bool(pc) != (same_cycle == 'retiring'):
                raise ValueError(f'Inconsistent retirement at cycle {cycle}')
            same_edge = origin == cycle and primary in active.split('|')
            if bool(stage) != bool(origin) or (origin and (
                    pc or not sample['tracks_bubbles'] or not (same_edge or 0 < int(origin) < int(cycle)))):
                raise ValueError(f'Invalid bubble origin at cycle {cycle}')
            if not origin:
                expected = 'unknown' if sample['tracks_bubbles'] and not pc else same_cycle
                if primary != expected:
                    raise ValueError(f'Missing bubble origin at cycle {cycle}')
        if count != sample['trace_cycles']:
            raise ValueError('Performance trace file has an incomplete cycle window')


def _measurement(output, hart, boundary, trace_limit, expected_cycles, expected_retiring):
    suffix = f'.hart{hart}' if hart else ''
    sample = json.loads((output / ('sample.json' + suffix)).read_text())
    validate_counts(sample, expected_cycles, expected_retiring)
    if sample['trace_cycles'] != min(sample['cycles'], trace_limit or 0):
        raise ValueError(f'Hart {hart} trace length disagrees with the requested cycle limit')
    trace = None
    if trace_limit is not None:
        path = output / ('cycles.csv' + suffix)
        validate_trace(path, sample)
        trace = {'path': path.name, 'cycles': sample['trace_cycles'],
                 'truncated': sample['trace_cycles'] < sample['cycles']}
    return {
        'hart': hart,
        'boundary': {**boundary, **{key: sample[key] for key in ('first_cycle', 'last_cycle', 'start_pc')}},
        'cycles': sample['cycles'],
        'tracks_bubbles': bool(sample['tracks_bubbles']),
        'primary': sample['primary'],
        'same_cycle': sample['same_cycle'],
        'active': sample['active'],
        'downstream': sample['downstream'],
        'overlap_cycles': sample['overlap_cycles'],
        'store_queue_probe': {'probed': bool(sample['queue_probe']), 'enabled': bool(sample['queue_enabled'])},
        'trace': trace,
    }


def publish(output, *, config, workload, boundary, trace_limit, expected_cycles=None,
            expected_retiring=None, cache_opt=False):
    # Hart 0 owns the benchmark markers and the independent retirement check.
    # Validate every peer before publishing one self-contained summary.
    profile = _measurement(output, 0, boundary, trace_limit, expected_cycles, expected_retiring)
    profile.update(schema_version=SCHEMA_VERSION, workload=workload, configuration=config)
    peers = []
    for hart, tile in enumerate(config.get('tiles', [])[1:], 1):
        if tile['profile_probe']:
            peers.append(_measurement(output, hart, boundary, trace_limit, None, None))
    if peers:
        profile['other_harts'] = peers
    if cache_opt:
        profile['cache_opt'] = cache_analysis.results(output / 'cache_opt.json')
    path = output / 'profile.json'
    temporary = path.with_suffix('.json.tmp')
    temporary.write_text(json.dumps(profile, indent=2) + '\n')
    temporary.replace(path)
    (output / 'sample.json').unlink()
    for peer in peers:
        (output / f"sample.json.hart{peer['hart']}").unlink()
    print(f'Performance profile: {path}', flush=True)
    return path
