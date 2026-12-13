"""Validate cache component settings for the SoC layout and tile-array composer.

Render the generated cache settings header and expose the selected protocol
so composition can check the fabric contract.
"""
from scripts.build import microarchitecture


def configuration(component, owner, channel='data'):
    allocates_lines = component.get('capabilities', {}).get('allocates_lines', True)
    if type(allocates_lines) is not bool:
        raise ValueError(f'{owner}: capabilities.allocates_lines must be a boolean')
    values = microarchitecture.resolve(component, owner)
    coherent = component.get('interfaces', {}).get('coherent')
    if 'COHERENCE_PROTOCOL' in component.get('microarchitecture_options', {}):
        if not allocates_lines:
            raise ValueError(f'{owner}: COHERENCE_PROTOCOL requires a line-allocating coherent cache')
        if not coherent:
            raise ValueError(f'{owner}: microarchitecture.COHERENCE_PROTOCOL requires interfaces.coherent')
    if coherent and allocates_lines and not isinstance(values.get('COHERENCE_PROTOCOL'), str):
        raise ValueError(f'{owner}: line-allocating coherent cache requires a COHERENCE_PROTOCOL identifier')
    selected = geometry(values, owner, channel)
    if 'PLRU_LEVELS' in values:
        if values.get('REPLACEMENT_POLICY') != 'TREE_PLRU':
            raise ValueError(f'{owner}: PLRU_LEVELS requires TREE_PLRU')
        if not selected or values['PLRU_LEVELS'][-1] != selected[1]:
            raise ValueError(f'{owner}: PLRU_LEVELS must end with the number of ways')
    namespace = 'DCACHE' if channel == 'data' else 'ICACHE'
    return microarchitecture.render(values, namespace)


BEAT_BYTES = 8


def geometry(values, owner, channel='data'):
    """Return (index bits, ways, line bytes) from resolved settings, or None.

    A cache declares its geometry with <P>IDX_W, <P>WAYS and <P>LINE_BYTES,
    where <P> is D for a data cache and I for an instruction cache. A cache
    that declares only the index width keeps the ways and line size its RTL fixes.
    """
    prefix = 'D' if channel == 'data' else 'I'
    index_w = values.get(prefix + 'IDX_W')
    ways = values.get(prefix + 'WAYS')
    line_bytes = values.get(prefix + 'LINE_BYTES')
    if ways is not None and (type(ways) is not int or ways < 1 or ways & (ways - 1)):
        raise ValueError(f'{owner}: microarchitecture.{prefix}WAYS={ways}: must be a power of two')
    if line_bytes is not None:
        if type(line_bytes) is not int or line_bytes < BEAT_BYTES or line_bytes & (line_bytes - 1):
            raise ValueError(f'{owner}: microarchitecture.{prefix}LINE_BYTES={line_bytes}: must be a power of '
                             f'two of at least one {BEAT_BYTES}-byte fabric beat')
        if type(index_w) is int and index_w + (line_bytes.bit_length() - 1) > 31:
            raise ValueError(f'{owner}: microarchitecture.{prefix}IDX_W={index_w} with {prefix}LINE_BYTES='
                             f'{line_bytes}: a 32-bit address needs at least one tag bit')
    if index_w is None and ways is None and line_bytes is None:
        return None
    return index_w, ways, line_bytes


def line_bytes(component, owner, channel):
    """Return the line size of a line-allocating cache that declares one, or None."""
    if component.get('capabilities', {}).get('allocates_lines', True) is False:
        return None
    selected = geometry(microarchitecture.resolve(component, owner), owner, channel)
    return None if selected is None else selected[2]


def check_memory(layout):
    """Reject storage that a selected cache line cannot tile.

    A data-cache line refills from installed RAM, and an instruction-cache line
    from ROM or RAM, so each region's origin and installed size must be whole lines.
    """
    for channel, regions in (('data', ('ram',)), ('instruction', ('rom', 'ram'))):
        path, _, component = layout.cache_components.get(channel, (None, None, {}))
        size = line_bytes(component, path, channel) if path is not None else None
        if size is None:
            continue
        for region in regions:
            for key in (f'{region}_base', f'{region}_bytes'):
                value = layout.memory[key]
                if value % size:
                    raise ValueError(f'{layout.memory_path}: {key}={value}: must be a multiple of the '
                                     f'{size}-byte {channel}-cache line of {path}')


def check_coherent_line(component, owner, fabric, fabric_path):
    """Return the cache's coherent line size after checking the fabric's support."""
    snooping = bool(fabric.get('interfaces', {}).get('coherent') or
                    fabric.get('capabilities', {}).get('snooped_master_beats'))
    if not component.get('interfaces', {}).get('coherent'):
        return
    size = line_bytes(component, owner, 'data')
    if size is None or not snooping:
        return size
    capabilities = fabric.get('capabilities', {})
    expected = capabilities.get('coherent_line_bytes')
    if type(expected) is not int:
        raise ValueError(f'{fabric_path}: a snooping fabric must declare capabilities.coherent_line_bytes')
    supported = capabilities.get('coherent_line_sizes')
    if supported is None and size != expected:
        raise ValueError(f'{owner}: DLINE_BYTES={size} differs from the {expected}-byte coherent line '
                         f'of fabric {fabric_path}')
    if isinstance(supported, list) and size not in supported:
        raise ValueError(f'{owner}: DLINE_BYTES={size} is outside the coherent line sizes {supported} '
                         f'of fabric {fabric_path}')
    return size


def coherence_configuration(size, fabric, owner):
    """Render the shared line size for coherent interfaces and reservation invalidation."""
    capabilities = fabric.get('capabilities', {})
    default = capabilities.get('coherent_line_bytes', 16)
    supported = capabilities.get('coherent_line_sizes', [default])
    if (not isinstance(supported, list) or
            any(type(value) is not int or value < BEAT_BYTES or value & (value - 1) for value in supported) or
            default not in supported or type(default) is not int):
        raise ValueError(f'{owner}: coherent line sizes must be powers of two of at least {BEAT_BYTES} bytes '
                         f'and include the default coherent line size')
    return microarchitecture.render({'LINE_BYTES': default if size is None else size}, 'COHERENCE')


def protocol(component):
    """Return the selected protocol of a validated cache, or None."""
    option = component.get('microarchitecture_options', {}).get('COHERENCE_PROTOCOL', {})
    return component.get('microarchitecture', {}).get('COHERENCE_PROTOCOL', option.get('default'))


def capabilities(component):
    values = dict(component.get('capabilities', {}))
    selected = protocol(component)
    if selected is not None:
        values['coherence_protocol'] = selected
    return values


BASELINE_SETS = 8


def extra_scan_cycles(layout):
    """Return extra clean/halt scan cycles beyond the baseline 8-set data cache."""
    if layout is None:
        return 0
    tiles = layout.tiles if getattr(layout, 'multitile', False) else (layout,)
    extra = 0
    for tile in tiles:
        entry = getattr(tile, 'cache_components', {}).get('data')
        if entry is None:
            continue
        path, _, component = entry
        if component.get('capabilities', {}).get('allocates_lines', True) is False:
            continue
        values = microarchitecture.resolve(component, path)
        didx_w = values.get('DIDX_W')
        if type(didx_w) is int:
            sets = 1 << didx_w
            if sets > BASELINE_SETS:
                extra = max(extra, sets - BASELINE_SETS)
    return extra


def cycle_limit(base, layout, *, explicit=None):
    """Return an explicit MAX_CYCLES override, or base plus extra data-cache scan cycles."""
    if explicit is not None:
        return explicit
    return base + extra_scan_cycles(layout)
