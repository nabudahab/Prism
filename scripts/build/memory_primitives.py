"""Replace the portable memory primitives of a design with an FPGA architecture's own files.

A memory primitive is a component whose entry point `memory_primitive` names one
module and one source file, the portable version. RTL instantiates the module and
lists the component as a dependency. Simulation and lint compile the portable
file.

An FPGA build compiles the file that the platform's architecture manifest gives
for that module. The manifest's [memory_primitives] table maps each module to a
source file beside the manifest, or to "portable" where the portable file already
builds the right memory. A module without an entry stops the build.
"""
from dataclasses import dataclass, field
from pathlib import Path

from scripts.build import manifests

ENTRY = 'memory_primitive'
PORTABLE = 'portable'


def supplied(components):
    """Map each primitive's portable source file to its module, for the loaded COMPONENTS."""
    result = {}
    for path, record in components.records.items():
        entry = record.get('entrypoints', {}).get(ENTRY)
        if entry is None:
            continue
        if len(entry['files']) != 1 or entry['files'] != record.get('files'):
            raise ValueError(f'{path}: entry point {ENTRY} and files must list the same single source file')
        result[(path.parent / entry['files'][0]).resolve()] = entry['top']
    return result


@dataclass(frozen=True)
class Architecture:
    """The memory choices of one architecture manifest.

    path is the manifest and owner names who selected it, for messages. files
    maps a module to its source file, or to None for the portable file.
    """
    path: Path
    owner: str
    files: dict = field(default_factory=dict)

    def sources(self, sources, primitives):
        """Return SOURCES with each file of PRIMITIVES, supplied()'s map, replaced for this architecture."""
        missing = sorted({primitives[path] for path in sources if path in primitives} - self.files.keys())
        if missing:
            raise ValueError(
                f'{self.owner}: {self.path} has no {", ".join(missing)} memory. In its [memory_primitives] table, '
                f'set {missing[0]} to a source file that builds it on this FPGA architecture, or to '
                f'"{PORTABLE}" if the portable file {_portable(missing[0], primitives)} does')
        return [self.files[primitives[path]] or path if path in primitives else path for path in sources]

    def inputs(self):
        """The manifest and source files that a build using this architecture depends on."""
        return [self.path, *(path for path in self.files.values() if path is not None)]


@dataclass(frozen=True)
class Undeclared:
    """Stands for the architecture of a platform that names none: any primitive stops the build."""
    owner: str
    path = None

    def sources(self, sources, primitives):
        used = sorted({primitives[path] for path in sources if path in primitives})
        if used:
            raise ValueError(f'{self.owner} declares no architecture, and this design uses the memory primitives '
                             f'{", ".join(used)}. Set architecture to an architecture manifest that supplies them')
        return list(sources)

    def inputs(self):
        return []


def _portable(module, primitives):
    return next(path for path, name in primitives.items() if name == module)


def load(path, owner=None):
    """Read an architecture manifest; OWNER names the platform that selects it."""
    path = Path(path).resolve()
    if not path.is_file():
        raise ValueError(f'{owner or path}: architecture names a missing manifest: {path}')
    data = manifests.load(path, manifests.COMPONENT)
    if 'extends' in data:
        raise ValueError(f'{path}: an architecture manifest lists every memory itself; remove extends')
    table = data.get('memory_primitives')
    if table is None:
        raise ValueError(f'{path}: an architecture manifest needs a [memory_primitives] table')
    files = {}
    for module, choice in table.items():
        if not isinstance(choice, str) or not choice:
            raise ValueError(f'{path}: memory_primitives.{module} must be a source file or "{PORTABLE}"')
        files[module] = None if choice == PORTABLE else (path.parent / choice).resolve()
        if files[module] is not None and not files[module].is_file():
            raise ValueError(f'{path}: memory_primitives.{module} names a missing source: {choice}')
    return Architecture(path, owner or str(path), files)


def for_platform(name):
    """Return the architecture that platform NAME selects, or an Undeclared one."""
    from scripts.build.platforms import load_platform, platform_path
    path = platform_path(name)
    selected = load_platform(path)[0].get('architecture')
    if selected is None:
        return Undeclared(f'Platform {name} ({path})')
    return load(selected, f'Platform {name}')
