"""Render fabric manifest settings into the header used by a SoC build.

The SoC layout and tile-array composer call configuration for their selected
fabric. The component owns the supported values and defaults.
"""
from scripts.build import microarchitecture


def configuration(component, owner):
    return microarchitecture.render(microarchitecture.resolve(component, owner), 'FABRIC')
