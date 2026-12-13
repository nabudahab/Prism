"""Validate component-owned microarchitecture settings and render their macros.

Cache and fabric generators pass the component manifest and the macro
prefix used by the RTL. Each manifest describes its allowed setting values
and any defaults.
"""
from scripts.build.components import rtl_identifier


def resolve(component, owner):
    """Return requested settings with any declared defaults."""
    requested = component.get('microarchitecture', {})
    options = component.get('microarchitecture_options', {})
    for name in requested:
        if name not in options:
            allowed = ', '.join(sorted(options)) or '(none)'
            raise ValueError(f'{owner}: unknown microarchitecture.{name}; allowed keys: {allowed}')

    values = {}
    for name, option in options.items():
        key = f'microarchitecture_options.{name}'
        if not rtl_identifier(name) or name == 'CONFIG_VH':
            raise ValueError(f'{owner}: {key} must name an unreserved SystemVerilog identifier')
        domain = option.keys() - {'default'}
        if domain == {'range'}:
            bounds = option['range']
            if (not isinstance(bounds, list) or len(bounds) != 2 or
                    any(type(bound) is not int for bound in bounds) or bounds[0] > bounds[1]):
                raise ValueError(f'{owner}: {key}.range must be two ascending integer bounds')
            low, high = bounds
            accepts = lambda value: type(value) is int and low <= value <= high
            expected = f'an integer in {low}..{high}'
        elif domain == {'values'}:
            choices = option['values']
            # A list holds either identifiers or integers, so a requested value
            # keeps the type that the RTL macro expects.
            integers = isinstance(choices, list) and bool(choices) and all(type(choice) is int for choice in choices)
            identifiers = isinstance(choices, list) and all(rtl_identifier(choice) for choice in choices)
            if (not isinstance(choices, list) or not choices or not (integers or identifiers) or
                    len(set(choices)) != len(choices)):
                raise ValueError(f'{owner}: {key}.values must be a nonempty list of unique SystemVerilog '
                                 'identifiers or unique integers')
            kind = int if integers else str
            accepts = lambda value, choices=choices, kind=kind: type(value) is kind and value in choices
            expected = ' or '.join(map(str, choices))
        elif domain == {'type'} and option['type'] == 'tree_levels':
            def accepts(value):
                return (isinstance(value, list) and bool(value)
                        and all(type(n) is int and 2 <= n < 2**31 and n & (n - 1) == 0 for n in value)
                        and all(a < b for a, b in zip(value, value[1:])))
            expected = 'an increasing array of powers of two starting at 2 or greater'
        elif domain == {'type'} and option['type'] == 'boolean':
            accepts = lambda value: type(value) is bool
            expected = 'a boolean'
        else:
            raise ValueError(f'{owner}: {key} must declare exactly one of range, values or type ("boolean" or "tree_levels")')

        if 'default' in option:
            if not accepts(option['default']):
                raise ValueError(f'{owner}: {key}.default must be {expected}')
            values[name] = option['default']
        if name in requested:
            if not accepts(requested[name]):
                raise ValueError(f'{owner}: microarchitecture.{name} must be {expected}')
            values[name] = requested[name]
    return values


def render(values, namespace):
    guard = f'PRISM_{namespace}_CONFIG_VH'
    lines = [f'`ifndef {guard}', f'`define {guard}']
    for name, value in sorted(values.items()):
        literal = f"1'b{int(value)}" if type(value) is bool else str(value)
        if isinstance(value, list):
            # Distinct powers of two encode the tree as a level mask.
            literal = str(sum(value))
        lines.append(f'`define PRISM_{namespace}_{name} {literal}')
    lines.append('`endif')
    return '\n'.join(lines) + '\n'
