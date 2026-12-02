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
