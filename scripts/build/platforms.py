"""Resolve a platform's FPGA part, entry point, sources and constraints.

Run: python3 scripts/build/platforms.py --platform NAME [--target ENTRY]
     [--format json|tcl|part]
Reads source/platform/NAME/platform.toml. json prints the
part and, with --target, the entry point's top, sources and constraints; tcl
(requires --target) sets platform_part, platform_top, platform_sources and
platform_constraints; part prints only the FPGA part for
scripts/vivado/synthesize.tcl. Rejects invalid names, missing entry
points/sources and missing constraints."""
import argparse
import json
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))
from scripts.build import manifests, memory_primitives, toolchains
from scripts.build.components import Components


def platform_path(name):
    if not isinstance(name, str) or not re.fullmatch(r'[a-z0-9_-]+', name):
        raise ValueError('Platform must be a simple directory name')
    return ROOT / 'source/platform' / name / 'platform.toml'


# Platform keys holding paths; each stays relative to the manifest that declares it.
PATH_KEYS = ('architecture', 'dependencies', 'files', 'include_dirs', 'test_dirs', 'entrypoints.*.files',
             'entrypoints.*.dependencies', 'entrypoints.*.constraints', 'test_runners.script',
             'system_clock.constraints', 'resources.*.constraints', 'resources.*.adapter')


def load_platform(path):
    """Return the platform manifest merged with its extends chain, every path absolute,
    and the manifest files from the first parent down."""
    return manifests.load_inherited(path, manifests.COMPONENT, PATH_KEYS)


def platform_defaults(name=None):
    """Return the platform's FPGA part, optional family, memory architecture and default tool selections."""
    if name is None:
        names = sorted(path.parent.name for path in ROOT.glob('source/platform/*/platform.toml') if path.is_file())
        raise ValueError('SoC FPGA builds require PLATFORM=<name>. Available platforms: ' + (', '.join(names) or 'none'))
    data = load_platform(platform_path(name))[0]
    toolchain = data.get('toolchain', toolchains.DEFAULT)
    if toolchain not in toolchains.NAMES:
        raise ValueError(f'Platform {name}: toolchain must be one of {", ".join(toolchains.NAMES)}; got {toolchain!r}')
    programmer = data.get('programmer', toolchains.DEFAULT_PROGRAMMER)
    if programmer not in toolchains.PROGRAMMERS:
        raise ValueError(f'Platform {name}: programmer must be one of {", ".join(toolchains.PROGRAMMERS)}; '
                         f'got {programmer!r}')
    cable = data.get('openfpgaloader_cable')
    if cable is not None and (not isinstance(cable, str) or not cable):
        raise ValueError(f'Platform {name}: openfpgaloader_cable must be a cable name; got {cable!r}')
    return {
        'part': part_number(data),
        'family': data.get('family'),
        'architecture': memory_primitives.for_platform(name),
        'toolchain': toolchain,
        'programmer': programmer,
        'openfpgaloader_cable': cable,
    }


def platform_part(name=None):
    return platform_defaults(name)['part']


def part_number(data):
    part = data.get('part')
    if not isinstance(part, str) or not re.fullmatch(r'[A-Za-z0-9_-]+', part):
        raise ValueError('Platform manifest must declare an FPGA part')
    return part


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--platform', required=True)
    parser.add_argument('--target', help='platform integration entry point')
    parser.add_argument('--format', choices=('json', 'tcl', 'part'), default='json')
    args = parser.parse_args()
    path = platform_path(args.platform)
    part = part_number(load_platform(path)[0])
    result = {'platform': args.platform, 'manifest': str(path), 'part': part}
    if args.target:
        components = Components()
        components.load(path)
        entry = components.entry(path, args.target)
        constraints = [Path(name) for name in load_platform(path)[0]['entrypoints'][args.target].get('constraints', [])]
        if any(not filename.is_file() for filename in constraints):
            raise ValueError('Platform target references a missing constraint file')
        result.update(top=entry['top'], sources=list(map(str, components.sources(path, args.target))),
                      constraints=list(map(str, constraints)))
    if args.format == 'part':
        print(part)
    elif args.format == 'tcl':
        if not args.target:
            parser.error('--format tcl requires --target')
        print('set platform_part {' + part + '}')
        print('set platform_top {' + result['top'] + '}')
        for name in ('sources', 'constraints'):
            print('set platform_' + name + ' [list ' + ' '.join('{' + p + '}' for p in result[name]) + ']')
    else:
        print(json.dumps(result, indent=2))


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError) as error:
        sys.exit(str(error))
