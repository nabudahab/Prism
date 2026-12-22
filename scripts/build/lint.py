"""Run Verilator lint on a SoC's synthesis top or one bench in its source closure.

Called by workflow.py for make lint SOC.toml [BENCH=FILE]. Private units
may use the source list declared by their core component. Other sources use
the SoC closure. A bench description's parameters override the top's parameters;
Verilator rejects a name the top does not declare as overridable. A nonzero
Verilator exit raises CalledProcessError."""
import os
from pathlib import Path

from scripts.build.bench_cases import private_unit_sources


def lint(layout, source='synthesis_top.sv', top=None, *, run, parameters=None):
    """Lint source (a path or a Layout source name) with top as the module; return the command.

    parameters maps top-level parameter names to override values.
    run(command, cwd=...) executes the command and raises on failure.
    """
    path = layout.resolve(source) if not Path(source).is_absolute() else Path(source)
    top = top or path.stem
    private = private_unit_sources(layout, path) if top == path.stem and not top.endswith('_tb') else []
    closure = private or [source for source in layout.files if source.suffix in ('.sv', '.v')]
    sources = list(dict.fromkeys([*closure, path]))
    overrides = {**layout.bench_parameters(path), **(parameters or {})}
    # Verilator 5.020 reports MISINDENT on correctly indented code at some source
    # offsets, so adding a comment line to an included file can raise it.
    command = [os.environ.get("VERILATOR", "verilator"), "--lint-only", "--timing",
               "-Wall", "-Wno-DECLFILENAME", "-Wno-UNUSEDSIGNAL", "-Wno-UNDRIVEN", "-Wno-UNUSEDPARAM",
               "-Wno-WIDTH", "-Wno-PINCONNECTEMPTY", "-Wno-MISINDENT", "--timescale-override", "1ns/1ps",
               *['-Wno-' + w for w in layout.core.get('lint_waivers', [])], *layout.verilator_flags(),
               '-I' + str(path.parent),
               *[f'-G{key}={value}' for key, value in overrides.items()],
               "--top-module", top, *map(str, sources)]
    run(command, cwd=layout.root)
    return command
