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
    namespace = 'DCACHE' if channel == 'data' else 'ICACHE'
    return microarchitecture.render(values, namespace)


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
