"""Resolve a SoC configuration into sources, tool flags and software artifacts.

Run: python3 scripts/build/layout.py --config NAME [--format json|sources|software]
Reads configs/ and component manifests, emits headers/metadata below build/,
and rejects incompatible interfaces, capacities, ISAs and component bindings."""
import argparse
import hashlib
import json
import os
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))
from scripts.build.manifests import write_changed
from scripts.build import manifests, memory_primitives
from scripts.build.components import Components, IDENTIFIER, path_list

REQUIRED_SOC_KEYS = {'name', 'tile', 'fabric', 'memory', 'assembly', 'boot_service', 'target_clock_mhz'}


def slot_define(hart, define):
    """Name hart's copy of a tile-selection define, without a repeated PRISM_ prefix."""
    return f'PRISM_SLOT{hart}_' + define.removeprefix('PRISM_')


class Layout:
    """Resolved source closure and generated integration inputs for one SoC selection."""

    def __init__(self, config=None, *, build_root=None, _config=None, _coherent_line=None):
        """Validate the selected contracts before exposing tool inputs and firmware metadata.

        _config replaces the inherited SoC record with one tile-array slot's
        resolved configuration; config_files still tracks its manifest chain.
        _coherent_line carries the array's line size to nonallocating slots.
        """
        selection = config or os.environ.get('CONFIG')
        if not selection:
            raise ValueError('Select a SoC manifest with --config or CONFIG')
        explicit = isinstance(selection, Path) or str(selection).endswith('.toml') or '/' in str(selection)
        self.root = ROOT
        if explicit:
            self.config_path = (ROOT / Path(selection).expanduser()).resolve()
        else:
            if not selection or any(c not in "abcdefghijklmnopqrstuvwxyz0123456789_-" for c in selection):
                raise ValueError("Configuration must be a simple name or a TOML file path")
            self.config_path = ROOT / "configs" / (selection + ".toml")
        self.config, self.config_files = manifests.load_inherited(
            self.config_path, manifests.SOC, manifests.SOC_PATHS, ('peripherals',))
        from scripts.build import tiles
        self.config = tiles.expand(self.config, self.config_path) if _config is None else _config
        required = REQUIRED_SOC_KEYS - {'tile'} if 'tiles' in self.config else REQUIRED_SOC_KEYS
        missing = required - self.config.keys()
        if missing:
            raise ValueError(f'{self.config_path}: missing SoC keys: ' + ', '.join(sorted(missing)))
        for key in ('files', 'include_dirs', 'test_dirs'):
            path_list(self.config, key, self.config_path)
        paths = [self.config[key] for key in ('name', 'fabric', 'memory', 'assembly')]
        if 'tile' in self.config:
            paths.append(self.config['tile'])
        if any(not isinstance(value, str) or not value for value in paths):
            raise ValueError(f'{self.config_path}: name, tile, fabric, memory and assembly must be nonempty strings')
        name = self.config.get('name', self.config_path.stem) if explicit else selection
        if not isinstance(name, str) or not name or any(c not in "abcdefghijklmnopqrstuvwxyz0123456789_-" for c in name):
            raise ValueError(f'{self.config_path}: name must contain lowercase letters, digits, underscores or hyphens')
        self.name = name
        # A SoC names its boot service, or false when simulation supplies the ROM image.
        service = self.config.get('boot_service')
        if service is not False and (not isinstance(service, str) or not service):
            raise ValueError(f'{self.config_path}: boot_service must be a boot-service manifest path or false')
        self.boot_service = Path(service) if service else None
        if self.boot_service is not None and not self.boot_service.is_file():
            raise ValueError(f'{self.config_path}: boot_service names a missing manifest: {self.boot_service}')
        # SoC synthesis, GLS and application simulation use this CPU clock.
        # A system's [clocks] table supplies the clocks for a board build.
        self.target_clock_mhz = self.config.get('target_clock_mhz')
        if not manifests.positive_number(self.target_clock_mhz):
            raise ValueError(f'{self.config_path}: target_clock_mhz must be a positive number of MHz')
        self.components = Components()
        self.config_root = self.config_path.parent
        self.multitile = False
        # Child layouts resolve one slot against the same inherited SoC paths.
        if (_config is None and
                Components().load(self.config['fabric']).get('integration', {}).get('tile_array')):
            from scripts.build.multitile import configure
            configure(self, selection, build_root=build_root)
            self._profile_bindings(self.tiles)
            return
        if 'tiles' in self.config:
            raise ValueError(f'{self.config_path}: a tiles list requires a tile-array fabric; describe one tile')
        self.tile_path = (self.config_root / self.config['tile']).resolve()
        self.tile, core_path = tiles.load(self.tile_path)
        self.core_path = core_path
        self.assembly_path = (self.config_root / self.config['assembly']).resolve()
        self.assembly = self.components.load(self.assembly_path)
        wrapper = self.assembly.get('synthesis_component')
        if not isinstance(wrapper, str) or not wrapper:
            raise ValueError(f'{self.assembly_path}: synthesis_component must name a component manifest')
        self.wrapper_path = (self.assembly_path.parent / wrapper).resolve()
        self.components.load(self.wrapper_path)
        self.core = self.components.load(core_path)
        self.core_root = core_path.parent
        self.manifests = [*self.config_files, self.tile_path, ROOT / 'scripts/build/tiles.py']
        from scripts.build.isa import resolve
        uarch_includes = [path.parent / directory for path in self.components.closure(core_path)
                          for directory in self.components.records[path].get('include_dirs', [])]
        self.isa, self.extensions, self.core = resolve(
            self.core, self.core_root, uarch_includes)
        from scripts.build.software import validate_capabilities
        validate_capabilities(self.core.get('capabilities', {}), self.core_root, manifest=self.core_path)
        identity = name
        # Two explicit manifests with the same name need separate build roots.
        if explicit:
            identity = 'objects/' + name + '-' + hashlib.sha256(str(self.config_path).encode()).hexdigest()[:10]
        self.build_root = ROOT / "build" / identity / self.isa
        if build_root is not None:
            self.build_root = Path(build_root).resolve()
        self.verify_dir = self.build_root / "verify"
        self.files, self.include_dirs, self.test_dirs = [], [], []
        self._add(self.config_path, self.config)
        for path in self.components.closure(self.assembly_path):
            self._add(path, self.components.records[path])
        for path in self.components.closure(core_path):
            self._add(path, self.components.records[path])
        self.generated = self.build_root / "generated"
        self.generated.mkdir(parents=True, exist_ok=True)
        from scripts.build.isa import configuration
        self._write_generated(self.generated / 'core_config.vh',
                              configuration(self.core, self.core_root / self.core['uarch']))
        # Search this SoC's generated headers before shared component paths.
        self.include_dirs.insert(0, self.generated)
        cache_defines = tiles.connect(self)
        from scripts.build.dcache import configuration as dcache_configuration, protocol
        for channel, header in (('data', 'dcache_config.vh'), ('instruction', 'icache_config.vh')):
            path, _, cache = self.cache_components.get(channel, (self.tile_path, None, {}))
            self.files.append(self._write_generated(
                self.generated / header, dcache_configuration(cache, path, channel)))
        self.memory_path = (self.config_root / self.config['memory']).resolve()
        from scripts.build.soc import configure
        component_defines = configure(self)
        from scripts.build.registers import layouts
        self.manifests.extend([*manifests.memory_map(self.memory_path)[1], ROOT / "scripts/build/memory.py",
                               ROOT / 'scripts/build/registers.py'])
        for path, _ in layouts(self.memory_path, self.memory['mmio']).values():
            _, inputs = manifests.load_inherited(path, manifests.COMPONENT, ())
            self.manifests.extend(inputs)
        for path in list(self.components.order):
            self._add(path, self.components.records[path])
        self.files.append(self.generated / 'soc_peripherals.sv')
        self.manifests.append(ROOT / 'scripts/build/soc.py')
        self.fabric_path = (self.config_root / self.config['fabric']).resolve()
        self.fabric = self.components.load(self.fabric_path)
        data_path, _, data_cache = self.cache_components.get('data', (self.tile_path, None, {}))
        selected_protocol = protocol(data_cache)
        if self.fabric.get('interfaces', {}).get('coherent') and selected_protocol is not None:
            supported = self.fabric.get('capabilities', {}).get('coherence', [])
            if not isinstance(supported, list) or selected_protocol not in supported:
                raise ValueError(f'{data_path}: COHERENCE_PROTOCOL {selected_protocol!r} is not supported '
                                 f'by fabric {self.fabric_path}')
        from scripts.build.dcache import check_coherent_line, check_memory, coherence_configuration
        line = check_coherent_line(data_cache, data_path, self.fabric, self.fabric_path)
        check_memory(self)
        self.files.append(self._write_generated(
            self.generated / 'coherence_config.vh',
            coherence_configuration(_coherent_line or line, self.fabric, self.fabric_path)))
        from scripts.build.fabric import configuration as fabric_configuration
        self._write_generated(self.generated / 'fabric_config.vh',
                              fabric_configuration(self.fabric, self.fabric_path))
        self.fabric_checks = self._verification(self.fabric_path, self.fabric)
        if type(self.tile_checks.get('cache_boundary')) is not bool:
            raise ValueError('Tile verification contract must declare cache_boundary applicability')
        if self.tile_checks['cache_boundary'] and (type(self.tile_checks.get('data_request_bits')) is not int or self.tile_checks['data_request_bits'] <= 0):
            raise ValueError('Cache verification contract requires a positive request-register count')
        if type(self.fabric_checks.get('stateless_controller')) is not bool:
            raise ValueError('Fabric verification contract must declare its statelessness check')
        if not self.core.get('interfaces', {}).get('cache') or self.core['interfaces']['cache'] != self.fabric.get('interfaces', {}).get('cache'):
            raise ValueError('Tile and fabric cache interface contracts are incompatible')
        if not self.fabric.get('interfaces', {}).get('memory') or self.fabric['interfaces']['memory'] != self.assembly.get('interfaces', {}).get('fabric'):
            raise ValueError('Fabric and SoC memory interface contracts are incompatible')
        if not self.core.get('interfaces', {}).get('report') or self.core['interfaces']['report'] != self.assembly.get('interfaces', {}).get('report'):
            raise ValueError('Tile and SoC retirement interface contracts are incompatible')
        count = self.config.get("num_tiles", 1)
        # The array composer checks the cluster; a child layout resolves one tile.
        array_fabric = self.fabric.get('integration', {}).get('tile_array', False)
        limit = self.assembly['max_harts'] if array_fabric else min(self.fabric['max_tiles'], self.assembly['max_harts'])
        if "tiles" in self.config or type(count) is not int or not 1 <= count <= limit:
            raise ValueError('Hart count exceeds the selected fabric/SoC compatibility limit')
        self.tile_entry = self.components.entry(core_path, 'tile')
        self.fabric_entry = self.components.entry(self.fabric_path, 'fabric')
        selection = "`ifndef TILE_SELECTION_VH\n`define TILE_SELECTION_VH\n" + f"`define PRISM_NUM_HARTS {count}\n"
        defines = list(dict.fromkeys([*self.core.get('integration', {}).get('defines', []),
                                      *tiles.integration_defines(self)]))
        for define in defines:
            if (not IDENTIFIER.fullmatch(define) or define.startswith('PRISM_SLOT') or
                    slot_define(0, define) in (slot_define(0, 'DCACHE'), slot_define(0, 'EXTENSIONS')) or
                    define in ('PRISM_NUM_HARTS', 'PRISM_TILE_MODULE', 'PRISM_FABRIC_MODULE',
                               'PRISM_CORE_EXTENSIONS', 'PRISM_TILE_ISA_ARG', 'PRISM_RETIREMENT_HARTS',
                               'PRISM_RETIREMENT_LANES',
                               'PRISM_TILE_ARRAY', 'PRISM_TILE_CLUSTER_MODULE', 'PRISM_FABRIC_COHERENT',
                               'PRISM_NUM_MASTERS', 'PRISM_FABRIC_MASTERS', 'PRISM_MULTI_HART')):
                raise ValueError(f'Invalid or reserved integration define: {define}')
            selection += f'`define {define}\n'
        selection += f"`define PRISM_TILE_MODULE {self.tile_entry['top']}\n"
        selection += f"`define PRISM_FABRIC_MODULE {self.fabric_entry['top']}\n"
        selection += f"`define PRISM_CORE_EXTENSIONS 26'h{self.extensions:07x}\n"
        selection += "`define PRISM_TILE_ISA_ARG\n"
        # Bit h is set when hart h's core writes retirement records.
        mask = (1 << count) - 1 if self.core['retirement_stream'] else 0
        selection += f"`define PRISM_RETIREMENT_HARTS 32'h{mask:x}\n"
        # Lanes of each hart's datapath_report_if, from the core package's RETIREMENT_LANES.
        selection += f"`define PRISM_RETIREMENT_LANES {self.core['capabilities']['retirement_lanes']}\n"
        # Per-hart copies of the defines above. A tile array keeps a global
        # define only when every slot declares it, so benches that probe one
        # hart test that hart's copy. PRISM_SLOT<h>_DCACHE is the data cache's
        # instance path below the tile's entry module.
        instance = self.core.get('integration', {}).get('data_cache_instance')
        if instance is not None and (not isinstance(instance, str) or
                                     not all(IDENTIFIER.fullmatch(part) for part in instance.split('.'))):
            raise ValueError(f'{core_path}: integration.data_cache_instance must be a dotted instance path')
        for hart in range(count):
            selection += ''.join(f'`define {slot_define(hart, define)}\n' for define in defines)
            selection += f"`define {slot_define(hart, 'EXTENSIONS')} 26'h{self.extensions:07x}\n"
            if instance is not None and 'data' in self.cache_components:
                selection += f"`define {slot_define(hart, 'DCACHE')} {instance}\n"
        selection += component_defines
        selection += cache_defines
        selection += "`endif\n"
        self._write_generated(self.generated / "tile_selection.vh", selection)
        self.include_dirs.insert(0, self.generated)
        self.core_inputs = [core_path.parent / f for f in self.core["files"]]
        self.vendor_files = []
        self.vendor_owners = []
        self.vendor_root = None
        if 'vendor' in self.core:
            from scripts.build.vendor import prepare
            self.vendor_files = prepare(self)
            self.files.extend(self.vendor_files)
        for path in self.components.closure(self.fabric_path):
            self._add(path, self.components.records[path])
        self.manifests.extend([*self.components.order, *self.components.inherited_files])
        self.manifests.extend([ROOT / 'scripts/build/components.py', ROOT / 'scripts/build/isa.py',
                               ROOT / 'scripts/build/fabric.py', ROOT / 'scripts/build/dcache.py',
                               ROOT / 'scripts/build/microarchitecture.py'])
        self._add(self.wrapper_path, self.components.records[self.wrapper_path])
        if 'core_synthesis' in self.core['entrypoints']:
            self.files.extend(self.components.sources(core_path, 'core_synthesis'))
        # All wrapper sources remain discoverable for direct leaf commands.
        for entry in self.components.records[self.wrapper_path]['entrypoints'].values():
            self.files.extend(self.wrapper_path.parent / f for f in entry['files'])
        for path in self.files + self.include_dirs:
            if not path.exists():
                raise FileNotFoundError(path)
        # Remove duplicates without losing dependency and include search order.
        self.files = list(dict.fromkeys(self.files))
        self.include_dirs = list(dict.fromkeys(self.include_dirs))
        self.test_dirs = list(dict.fromkeys(self.test_dirs))
        from scripts.build.software import target_description
        self.software_target = target_description(self)
        self._write_generated(self.generated / 'software-target.json',
                              json.dumps(self.software_target, indent=2) + '\n')
        from scripts.software_target import compiler_makefile
        self._write_generated(self.generated / 'compiler.mk', compiler_makefile(self.software_target))

        if _config is None:
            self._profile_bindings([self] * count)

    def _profile_bindings(self, tiles):
        from scripts.build.performance import probe_bindings
        self._write_generated(self.generated / 'profile_slots.svh', probe_bindings(tiles, self.multitile))

    def tile_clock_gaps(self):
        """Return why a tile cannot run on its own clock here; empty when it can.

        A tile clock crossing carries only the interfaces the assembly lists in
        tile_clock_crossing.interfaces, and it paces write-back beats, so the
        fabric must declare capabilities.paced_line_beats.
        """
        crossing = self.assembly.get('tile_clock_crossing', {}).get('interfaces', [])
        interfaces = self.fabric.get('interfaces', {})
        gaps = [f'assembly {self.assembly_path} to list {interfaces[key]} in tile_clock_crossing.interfaces'
                for key in ('cache', 'coherent') if interfaces.get(key) and interfaces[key] not in crossing]
        if self.fabric.get('capabilities', {}).get('paced_line_beats') is not True:
            gaps.append(f'fabric {self.fabric_path} to declare capabilities.paced_line_beats = true')
        return gaps

    def _write_generated(self, path, text):
        return write_changed(path, text)

    def _verification(self, path, component):
        if not component.get('verification'):
            raise ValueError(f'{path}: missing component verification contract')
        contract = (path.parent / component['verification']).resolve()
        self.manifests.append(contract)
        return manifests.load(contract, manifests.CHECKS)

    def _add(self, path, data):
        """Collect the files and search directories that the manifest at path lists or generates."""
        base = path.parent
        if 'generator' in data:
            from scripts.build.generator import outputs
            self.files.extend(outputs(path, data))
        self.files.extend((base / p).resolve() for p in data.get("files", []))
        self.include_dirs.extend((base / p).resolve() for p in data.get("include_dirs", []))
        self.test_dirs.extend((base / p).resolve() for p in data.get("test_dirs", []))

    def source(self, name):
        matches = [p for p in self.files if p.name == Path(name).name]
        if len(matches) != 1:
            raise ValueError(f"Expected one manifest source for {name}, got {matches}")
        return matches[0]

    def bench(self, name):
        """Prefer a core-private harness; require exactly one remaining filename match."""
        matches = list(dict.fromkeys(d / Path(name).name for d in self.test_dirs if (d / Path(name).name).is_file()))
        # A tile may supply a harness tailored to its private instruction port.
        private = [p for p in matches if p.is_relative_to(self.core_root)]
        if private:
            matches = private
        if len(matches) != 1:
            raise ValueError(f"Expected one available testbench for {name}, got {matches}.")
        return matches[0]

    def resolve(self, name):
        path = Path(name)
        if path.is_file():
            return path.resolve()
        return self.bench(path.name) if path.stem.endswith("_tb") else self.source(path.name)

    def bench_parameters(self, bench):
        """Pass selected ISA and retirement-report support into parameterized benches."""
        import re
        source = Path(bench).read_text()
        parameters = {}
        if re.search(r'parameter\s+logic\s*\[25:0\]\s+EXTENSIONS\b', source):
            parameters['EXTENSIONS'] = f"26'h{self.extensions:07x}"
        if re.search(r'parameter\s+bit\s+CHECK_RETIREMENT\b', source):
            parameters['CHECK_RETIREMENT'] = int(self.core['retirement_stream'])
        return parameters

    def verilator_flags(self):
        return [arg for d in self.include_dirs for arg in ("-I" + str(d), "-y", str(d))]

    def xsim_flags(self):
        return [arg for d in self.include_dirs for arg in ("-i", str(d))]

    def synthesis_sources(self, hierarchy='soc', *, wrapper=True, architecture=None):
        """Select entry-point units for the requested hierarchy, including generated components.

        An FPGA build passes the ARCHITECTURE whose files replace the portable
        memory primitives (memory_primitives.py)."""
        sources = self._portable_sources(hierarchy, wrapper)
        if architecture is None:
            return sources
        return architecture.sources(sources, self.memory_primitives())

    def memory_primitives(self):
        """Map the portable source of every memory primitive this SoC loads to its module."""
        graphs = [self, *(self.tiles if self.multitile else [])]
        return {path: module for graph in graphs
                for path, module in memory_primitives.supplied(graph.components).items()}

    def _portable_sources(self, hierarchy, wrapper):
        if self.multitile and hierarchy in ('core', 'tile'):
            raise ValueError('A tile-array SoC builds a cluster; use cpu or soc scope')
        if hierarchy == 'core':
            entry = 'core_synthesis' if wrapper else 'core'
            if wrapper:
                self.synthesis_top(hierarchy)  # Diagnose missing adapters before invoking tools.
            return list(dict.fromkeys(self.components.sources(self.core_path, entry) + self.vendor_files))
        from scripts.build.tiles import sources as cache_sources
        sources = (list(self.tile_sources) if self.multitile else
                   self.components.sources(self.core_path, 'tile') + cache_sources(self) + self.vendor_files)
        if hierarchy != 'tile':
            entry = self.components.entry(self.assembly_path, hierarchy)
            if entry.get('components') != ['tile', 'fabric']:
                raise ValueError('This SoC adapter requires tile and fabric components in that order')
            sources += self.components.sources(self.fabric_path, 'fabric')
            sources += self.components.sources(self.assembly_path, hierarchy)
            if hierarchy == 'soc':
                from scripts.build.soc import sources as soc_sources
                sources += soc_sources(self)
        if wrapper:
            sources += self.components.sources(self.wrapper_path, hierarchy)
        return list(dict.fromkeys(sources))

    @property
    def peripheral_hz(self):
        """Peripheral clock of SoC synthesis, GLS and application simulation.

        100 MHz, or the highest rate that every installed device's
        peripheral_clock limits allow. A system's clocks replace it on a board.
        """
        limits = [device['data']['peripheral_clock'] for device in self.peripherals
                  if 'peripheral_clock' in device['data']]
        return min([100_000_000, *(limit['max_hz'] for limit in limits)])

    def synthesis_top(self, hierarchy='soc'):
        if hierarchy == 'core':
            if 'core_synthesis' not in self.core['entrypoints']:
                raise ValueError(f'{self.core_path}: native-core synthesis requires a component-owned '
                                 'entrypoints.core_synthesis flat-port adapter; use BOUNDARY=tile '
                                 'until this component supplies one')
            return self.components.entry(self.core_path, 'core_synthesis')['top']
        return self.components.entry(self.wrapper_path, hierarchy)['top']

    def digest(self):
        digest = hashlib.sha256()
        for p in sorted(self.files + self.core_inputs + self.manifests + [Path(__file__),
                ROOT / "scripts/vivado/synthesize.tcl", ROOT / "scripts/vivado/synthesis_reports.tcl",
                ROOT / "Makefile", ROOT / "scripts/workflow.py",
                self.generated / "tile_selection.vh"]):
            digest.update(str(p.relative_to(ROOT) if p.is_relative_to(ROOT) else p).encode())
            digest.update(p.read_bytes())
        return digest.hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config")
    parser.add_argument('--hierarchy', choices=('core', 'tile', 'cpu', 'soc'), default='soc')
    parser.add_argument("--format", choices=("json", "tcl", "verilator", "xsim", "sources", "software"), default="json")
    parser.add_argument('--architecture', type=Path, help='architecture manifest whose memories --format tcl lists')
    parser.add_argument('--march', help='validate an explicit compiler profile with --format software')
    parser.add_argument('--abi', help='validate an explicit compiler ABI with --format software')
    parser.add_argument('--runtime', type=Path, help='software runtime profile for --format software')
    args = parser.parse_args()
    if (args.march or args.abi or args.runtime) and args.format != 'software':
        parser.error('--march/--abi/--runtime require --format software')
    if args.architecture and args.format != 'tcl':
        parser.error('--architecture requires --format tcl')
    layout = Layout(args.config)
    if args.format == "tcl":
        print("set layout_num_tiles " + str(layout.config.get('num_tiles', 1)))
        print(f"set layout_peripheral_period {1e9 / layout.peripheral_hz:.3f}")
        print("set layout_cache_boundary " + str(int(layout.tile_checks['cache_boundary'])))
        print("set layout_data_request_bits " + str(layout.tile_checks.get('data_request_bits', 0)))
        print("set layout_response_capture_registers {" + " ".join(layout.tile_checks.get('response_capture_registers', [])) + "}")
        print("set layout_description {" + str(layout.config.get('num_tiles', 1)) +
              " tile(s); " + layout.memory['bus'] + " bus; " +
              str(layout.memory['ram_bytes'] // 1024) + " KiB RAM; " +
              str(layout.memory['rom_bytes'] // 1024) + " KiB ROM; system.sv assembly}")
        print("set layout_fabric_combinational " + str(int(layout.fabric_checks['stateless_controller'])))
        print('set layout_synthesis_top ' + layout.synthesis_top(args.hierarchy))
        architecture = (memory_primitives.load(args.architecture) if args.architecture
                        else memory_primitives.Undeclared('This source list'))
        sources = layout.synthesis_sources(args.hierarchy, architecture=architecture)
        for name, paths in (("layout_include_dirs", layout.include_dirs), ("layout_sources", sources)):
            print("set " + name + " [list " + " ".join("{" + str(p) + "}" for p in paths) + "]")
    elif args.format in ("verilator", "xsim"):
        print(" ".join(layout.verilator_flags() if args.format == "verilator" else layout.xsim_flags()))
    elif args.format == "sources":
        print(" ".join(str(p) for p in sorted(layout.files) if p.suffix in (".sv", ".v")))
    elif args.format == 'software':
        from scripts.build.software import target_description
        print(json.dumps(target_description(layout, march=args.march, abi=args.abi, runtime=args.runtime), indent=2))
    else:
        print(json.dumps({"config": str(layout.config_path),
                          'build_root': str(layout.build_root),
                          'generated': str(layout.generated),
                          'entrypoints': layout.core['entrypoints'],
                          'interfaces': layout.core['interfaces'],
                          'dependencies': list(map(str, layout.components.order)),
                          "isa": layout.isa, "extensions": layout.extensions,
                          **({'tiles': layout.tile_records} if layout.multitile else {}),
                          "files": list(map(str, layout.files)),
                          "include_dirs": list(map(str, layout.include_dirs)),
                          "test_dirs": list(map(str, layout.test_dirs))}, indent=2))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError) as error:
        sys.exit(str(error))
