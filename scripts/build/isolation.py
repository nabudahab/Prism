"""Namespace preprocessed SV for independently selected SoCs.

Imported by system. namespace() returns translated text and its
name map, rejecting duplicate design units."""
import re

TOKEN = re.compile(r'//[^\n]*|/\*[\s\S]*?\*/|"(?:\\.|[^"\\])*"|[A-Za-z_][A-Za-z0-9_$]*')


def design_units(text):
    """List every module, interface, package and primitive declared in text."""
    # Mask comments and strings before locating declarations.
    clean = TOKEN.sub(lambda m: ' ' * len(m[0]) if m[0].startswith(('//', '/*', '"')) else m[0], text)
    # A module, interface or package header may name a lifetime before the unit name.
    return re.findall(r'\b(?:module|interface|package|primitive)\s+(?:(?:automatic|static)\s+)?'
                      r'([A-Za-z_][A-Za-z0-9_$]*)', clean)


def namespace(text, prefix, public, protected=()):
    """Prefix every module, interface, package and primitive declared in text, except public.

    Every identifier token equal to a declared name is renamed, which covers
    instantiations and package references; comments and string literals are
    matched as whole tokens and stay unchanged. Protected wrapper ports must
    not share a design-unit name. Returns (text, {old: new}).
    """
    declarations = design_units(text)
    if len(declarations) != len(set(declarations)):
        raise ValueError('Duplicate design-unit declarations in isolated SoC')
    names = {name: prefix + name for name in declarations if name != public}
    collisions = set(names) & set(protected)
    if collisions:
        raise ValueError('SoC ports collide with isolated design-unit names: ' + ', '.join(sorted(collisions)))
    return TOKEN.sub(lambda m: names.get(m[0], m[0]), text), names
