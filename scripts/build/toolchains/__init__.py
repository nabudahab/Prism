"""FPGA toolchain backends for board builds, selected by the TOOLCHAIN Make variable.

workflow.py turns a system's board binding into a BoardDesign
(system_platform.board_design), then drives one backend through these steps:

    tool = load(name, output=..., threads=..., run=...)
    tool.check(design)                     # reject what the tool cannot build
    tool.write(design, stage, goal)        # scripts and inputs under tool.directory
    record = tool.synthesize()             # synthesis record holding 'key'
    implementation.implement(tool.directory / 'implementation', ...,
                             tool.attempt_command, strategies=tool.strategies_path,
                             routed=tool.routed_artifact, names=tool.strategy_names(effort),
                             export=lambda attempt: tool.export(attempt, image))

run(command, cwd, log) runs one tool and returns (returncode, output text). The
Vivado backend writes into the board directory itself; every other backend
writes into board/<name>/, so attempts of different toolchains never share a
directory. program_command() chooses the tool that loads a bitstream.
"""
from dataclasses import asdict
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
from typing import Protocol

from scripts.build.manifests import write_changed

NAMES = ('vivado', 'placebo', 'vivado-placebo', 'openxc7', 'quartus')
DEFAULT = 'vivado'
PROGRAMMERS = ('vivado', 'openfpgaloader', 'quartus')
DEFAULT_PROGRAMMER = 'vivado'


class Toolchain(Protocol):
    """What workflow.py and bitstream.json use from a backend.

    name: the TOOLCHAIN value. label: the tool's name in messages.
    criterion: the implementation.CRITERIA slacks an attempt must keep
    non-negative. timing_check: what routed timing analysis covers, recorded
    in bitstream.json: 'setup-hold', or 'setup-estimate' for setup slack alone.
    strategies_path: the strategy table that implementation.table() reads.
    routed_artifact: the file each attempt writes for its routed design.
    synthesis_checkpoint: the netlist file that synthesis writes in directory.
    bitstream_artifact: the output bitstream filename written in implementation/.
    reports: files of the implementation directory that bitstream.json lists.
    directory: where write() put the backend's files; files: what it wrote,
    including 'manifest', the provenance record whose 'inputs' bitstream.json
    rehashes.
    """
    name: str
    label: str
    criterion: str
    timing_check: str
    strategies_path: Path
    routed_artifact: str
    synthesis_checkpoint: str
    bitstream_artifact: str
    reports: tuple
    directory: Path
    files: dict

    def identity(self) -> dict:
        """The tool installation and device data an attempt's result depends on."""

    def version(self) -> str:
        """One line naming the tool version, or 'unavailable'."""

    def check(self, design) -> None:
        """Raise ValueError for a board design this tool cannot build."""

    def write(self, design, stage, goal) -> dict:
        """Write the scripts and inputs of STAGE (synth, implement or bitstream) for GOAL."""

    def synthesize(self) -> dict:
        """Run or reuse synthesis; return its record with 'key'."""

    def attempt_command(self, target, strategy_file) -> list:
        """argv of one implementation attempt into TARGET with one strategy file."""

    def attempt_inputs(self) -> list:
        """Files an attempt reads that its argv and the synthesis key do not cover."""

    def strategy_names(self, effort) -> list | None:
        """Strategies to try instead of the table's EFFORT list, or None."""

    def export(self, attempt, image) -> bool:
        """Write the bitstream of a passing ATTEMPT to IMAGE; return whether it exists."""

    def timing_advice(self, attempt) -> str:
        """Text added to a timing-miss error for the kept ATTEMPT."""


def load(name, *, output, threads, run, environ=None):
    """Return the backend for TOOLCHAIN=NAME writing under OUTPUT with THREADS workers."""
    environ = os.environ if environ is None else environ
    if name == 'vivado':
        from scripts.build.toolchains.vivado import Vivado
        return Vivado(output=output, threads=threads, run=run, environ=environ)
    if name in ('placebo', 'vivado-placebo'):
        from scripts.build.toolchains.placebo import Placebo
        return Placebo(output=output, threads=threads, run=run, environ=environ, netlist=name == 'vivado-placebo')
    if name == 'openxc7':
        from scripts.build.toolchains.openxc7 import OpenXC7
        return OpenXC7(output=output, threads=threads, run=run, environ=environ)
    if name == 'quartus':
        from scripts.build.toolchains.quartus import Quartus
        return Quartus(output=output, threads=threads, run=run, environ=environ)
    raise ValueError('TOOLCHAIN must be one of ' + ', '.join(NAMES))


def provenance(design, directory, stage, inputs, **fields):
    """Write directory/manifest.json: the board binding, STAGE and the sha256 of every input."""
    record = {'board': asdict(design.board), 'stage': stage, **fields,
              'inputs': {str(path): hashlib.sha256(Path(path).read_bytes()).hexdigest() for path in inputs}}
    path = directory / 'manifest.json'
    write_changed(path, json.dumps(record, indent=2) + '\n')
    return path


def stat_identity(path):
    """Path, size and modification time of a file or directory, or None for an unset path.

    Device graphs and databases are too large to hash on every build; a
    replaced file changes its size or time.
    """
    if not path:
        return None
    path = Path(path).expanduser()
    if not path.exists():
        return {'path': str(path), 'exists': False}
    status = path.stat()
    return {'path': str(path.resolve()), 'bytes': status.st_size, 'mtime_ns': status.st_mtime_ns}


_EXECUTABLE_CACHE = {}


def executable_identity(command, version_argument):
    """Executable path, size, time and version text of COMMAND, found on PATH or as a file."""
    found = shutil.which(command) or (command if Path(command).is_file() else None)
    if found is None:
        return {'command': command, 'available': False}
    executable = Path(found).resolve()
    status = executable.stat()
    cache_key = (str(executable), status.st_size, status.st_mtime_ns, version_argument)
    cached = _EXECUTABLE_CACHE.get(cache_key)
    if cached is not None:
        return dict(cached)
    try:
        version = subprocess.run([str(executable), version_argument], capture_output=True, text=True,
                                 check=True).stdout
    except (OSError, subprocess.CalledProcessError) as error:
        return {'executable': str(executable), 'bytes': status.st_size, 'mtime_ns': status.st_mtime_ns,
                'version': f'unavailable: {error}'}
    record = {'executable': str(executable), 'bytes': status.st_size, 'mtime_ns': status.st_mtime_ns,
              'version': version.strip()}
    _EXECUTABLE_CACHE[cache_key] = record
    return dict(record)


def program_command(programmer, bitstream, values, environ=None, *, cable=None, part=''):
    """argv that loads BITSTREAM into the FPGA with PROGRAMMER, and the variables it rejects.

    Returns (argv, rejected): HW_TARGET and HW_SERVER select a Vivado hardware
    server target and CABLE one of the connected Quartus programmers, so each
    programmer rejects the other's variables. cable is the platform's
    openfpgaloader_cable; None lets openFPGALoader choose. Vivado programs the
    one connected FPGA that matches part. Only quartus loads a .sof image, and it
    loads no other kind.
    """
    environ = os.environ if environ is None else environ
    if programmer not in PROGRAMMERS:
        raise ValueError('PROGRAMMER must be one of ' + ', '.join(PROGRAMMERS))
    if bitstream and (Path(bitstream).suffix == '.sof') != (programmer == 'quartus'):
        raise ValueError(f'PROGRAMMER={programmer} cannot load {bitstream}')
    if programmer == 'openfpgaloader':
        command = [environ.get('OPENFPGALOADER', 'openFPGALoader')]
        if cable:
            command += ['--cable', cable]
        return [*command, str(bitstream)], ('HW_TARGET', 'HW_SERVER', 'CABLE')
    if programmer == 'quartus':
        from scripts.build.toolchains.quartus import program_command as quartus_program
        return quartus_program(bitstream, values, environ), ('HW_TARGET', 'HW_SERVER')
    from scripts.build.toolchains.vivado import program_command as vivado_program
    return vivado_program(bitstream, values, environ, part=part), ('CABLE',)
