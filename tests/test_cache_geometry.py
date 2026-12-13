"""Check cache manifest geometry, compiled constants, build identities and
systems that switch between one tile and an array.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_cache_geometry
"""
from contextlib import nullcontext
from copy import deepcopy
import json
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import tomllib
import unittest
from unittest.mock import patch
import xml.etree.ElementTree as ET

from scripts.build import artifacts, bench_cases, component_tests, dcache, implementation, lint
from scripts.build.components import Components
from scripts.build.layout import Layout
from scripts.build.objects import Bench
from scripts.build.system import Clock, SoC, System, SystemLayout
from scripts.build.tiles import load as load_tile
from tests.soc_inputs import fixture_input, fixture_path, soc_text
from tests.tile_inputs import tile_soc, transport_for

ROOT = Path(__file__).resolve().parents[1]
CACHES = ROOT / 'source/caches'
ARRAY_SOC = fixture_path('populated_pair')


def integer_choices(record):
    """Integer value lists of a cache manifest, such as its ways and line size."""
    return {key: option['values'] for key, option in record.get('microarchitecture_options', {}).items()
            if all(type(value) is int for value in option.get('values', ['']))}


def cache_options():
    for path in sorted(CACHES.glob('*/component.toml')):
        record = Components().load(path)
        channel = next((channel for channel in ('data', 'instruction')
                        if channel + '_cache' in record.get('entrypoints', {})), None)
        ranges = {key: option['range'] for key, option in record.get('microarchitecture_options', {}).items()
                  if 'range' in option}
        if channel is not None and ranges:
            yield path, record, channel, ranges


def geometry(record, ranges):
    values = record.get('microarchitecture', {})
    options = record['microarchitecture_options']
    names = [*ranges, *integer_choices(record)]
    return {name: values.get(name, options[name].get('default')) for name in names
            if name in values or 'default' in options[name]}


def changed_geometry(record, ranges):
    """Change every range setting by one and every integer list setting to another choice."""
    choices = integer_choices(record)
    changed = {}
    for name, value in geometry(record, ranges).items():
        if name in ranges and ranges[name][0] < ranges[name][1]:
            changed[name] = value + 1 if value < ranges[name][1] else value - 1
        elif name in choices and len(choices[name]) > 1:
            changed[name] = next(choice for choice in choices[name] if choice != value)
    return changed


def cache_contexts():
    for path, record, channel, ranges in cache_options():
        if record.get('test_tile'):
            yield path, record, channel, ranges


class CacheGeometryTests(unittest.TestCase):
    """Trace manifest settings through generated headers, build identity, slots and switched systems."""

    def setUp(self):
        (ROOT / 'local').mkdir(exist_ok=True)
        temporary = tempfile.TemporaryDirectory(dir=ROOT / 'local', prefix='cache-geometry-')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)

    def variant(self, parent, **values):
        path = self.root / (parent.parent.name + '.toml')
        path.write_text(f'extends = {json.dumps(str(parent))}\n'
                        '[microarchitecture]\n' +
                        ''.join(f'{key} = {json.dumps(value)}\n' for key, value in values.items()))
        return path

    def layout(self, parent, record, channel, cache):
        name = parent.parent.name
        context = (parent.parent / record['test_tile']).resolve()
        tile, core = load_tile(context)
        caches = {key: (context.parent / tile[key]).resolve() if tile[key] else False
                  for key in ('data_cache', 'instruction_cache')}
        caches[channel + '_cache'] = cache
        config = tile_soc(self.root / name, core, **caches)
        return Layout(config, build_root=self.root / name / 'layout')

    def test_manifest_values_render_defines_and_reject_invalid_types_and_ranges(self):
        for parent, _, channel, ranges in cache_options():
            namespace = 'DCACHE' if channel == 'data' else 'ICACHE'
            for key, (minimum, maximum) in ranges.items():
                for value in (minimum, maximum):
                    with self.subTest(cache=parent, key=key, value=value):
                        path = self.variant(parent, **{key: value})
                        record = Components().load(path)
                        self.assertIn(f'`define PRISM_{namespace}_{key} {value}\n',
                                      dcache.configuration(record, path, channel))
                for value in (minimum - 1, maximum + 1, True, False, '3', 1.5, [3]):
                    with self.subTest(cache=parent, key=key, value=value):
                        path = self.variant(parent, **{key: value})
                        with self.assertRaisesRegex(ValueError,
                                str(path) + r': microarchitecture\.' + key + ' must be an integer in'):
                            Components().load(path)

    def test_policy_and_level_mask_follow_each_cache_manifest(self):
        checked = set()
        for parent, record, channel, _ in cache_options():
            options = record['microarchitecture_options']
            if 'PLRU_LEVELS' not in options:
                continue
            checked.add(channel)
            namespace = 'DCACHE' if channel == 'data' else 'ICACHE'
            ways = namespace[0] + 'WAYS'
            for policy in ('TREE_PLRU', 'FIFO', 'RANDOM', 'LRU', 'CUSTOM'):
                path = self.variant(parent, REPLACEMENT_POLICY=policy, **{ways: 8})
                header = dcache.configuration(Components().load(path), path, channel)
                self.assertIn(f'PRISM_{namespace}_REPLACEMENT_POLICY {policy}\n', header)
                self.assertNotIn('PLRU_LEVELS', header)
            for levels in ([2, 4, 8], [2, 8], [4, 8], [8]):
                path = self.variant(parent, PLRU_LEVELS=levels, **{ways: 8})
                header = dcache.configuration(Components().load(path), path, channel)
                self.assertIn(f'PRISM_{namespace}_PLRU_LEVELS {sum(levels)}\n', header)
            for levels in ([], [1, 8], [True, 8], [4, 2, 8], [2, 2, 8], [3, 8], [2, 4], 8):
                with self.subTest(levels=levels), self.assertRaisesRegex(ValueError, 'PLRU_LEVELS'):
                    Components().load(self.variant(parent, PLRU_LEVELS=levels, **{ways: 8}))
            with self.assertRaisesRegex(ValueError, 'requires TREE_PLRU'):
                Components().load(self.variant(parent, PLRU_LEVELS=[2], REPLACEMENT_POLICY='FIFO'))
            with self.assertRaisesRegex(ValueError, 'REPLACEMENT_POLICY'):
                Components().load(self.variant(parent, REPLACEMENT_POLICY='BELADY_OPT'))
        self.assertEqual(checked, {'instruction', 'data'})

    def test_fixture_cache_uses_its_own_range_and_integer_default(self):
        manifest = self.root / 'fixture_cache.toml'
        source = self.root / 'fixture_cache.sv'
        source.write_text('`include "dcache_config.vh"\nmodule fixture_cache;\n'
                          '    localparam int WAYS = `PRISM_DCACHE_WAYS;\nendmodule\n')
        text = """name = "fixture_cache"
[entrypoints.data_cache]
top = "fixture_cache"
files = ["fixture_cache.sv"]

[microarchitecture_options.WAYS]
range = [2, 5]
default = 2
"""
        manifest.write_text(text)
        record = Components().load(manifest)
        self.assertIn('`define PRISM_DCACHE_WAYS 2\n', dcache.configuration(record, manifest))
        manifest.write_text(text + '[microarchitecture]\nWAYS = 5\n')
        record = Components().load(manifest)
        self.assertIn('`define PRISM_DCACHE_WAYS 5\n', dcache.configuration(record, manifest))
        self.assertIn('range = [2, 5]', text)
        for bounds in ('[5, 2]', '[true, 5]', '[2]', '"2..5"'):
            manifest.write_text(text.replace('range = [2, 5]', f'range = {bounds}'))
            with self.subTest(bounds=bounds), self.assertRaisesRegex(ValueError, 'ascending integer bounds'):
                Components().load(manifest)
        self.assertIn('default = 2', text)
        manifest.write_text(text.replace('default = 2', 'default = 6') + '[microarchitecture]\nWAYS = 5\n')
        with self.assertRaisesRegex(ValueError, r'WAYS.default must be an integer in 2\.\.5'):
            Components().load(manifest)

    def test_integer_value_lists_render_each_choice_and_reject_others(self):
        checked = 0
        for parent, record, channel, _ in cache_options():
            namespace = 'DCACHE' if channel == 'data' else 'ICACHE'
            for key, choices in integer_choices(record).items():
                for value in choices:
                    with self.subTest(cache=parent, key=key, value=value):
                        path = self.variant(parent, **{key: value})
                        self.assertIn(f'`define PRISM_{namespace}_{key} {value}\n',
                                      dcache.configuration(Components().load(path), path, channel))
                        checked += 1
                for value in (max(choices) * 2 + 1, str(choices[0]), True, 1.5):
                    with self.subTest(cache=parent, key=key, value=value):
                        path = self.variant(parent, **{key: value})
                        with self.assertRaisesRegex(ValueError, rf'microarchitecture\.{key} must be '):
                            Components().load(path)
        self.assertTrue(checked)

    def fixture_cache(self, options, values=''):
        manifest = self.root / 'fixture_cache.toml'
        (self.root / 'fixture_cache.sv').write_text('module fixture_cache; endmodule\n')
        manifest.write_text('name = "fixture_cache"\n[entrypoints.data_cache]\ntop = "fixture_cache"\n'
                            'files = ["fixture_cache.sv"]\n' + options +
                            ('[microarchitecture]\n' + values if values else ''))
        return manifest

    def test_value_lists_hold_only_identifiers_or_only_integers(self):
        for choices in ('[1, "TWO"]', '[2, 2]', '[]', '[true, false]', '[1.5]'):
            with self.subTest(choices=choices), self.assertRaisesRegex(ValueError, 'unique integers'):
                Components().load(self.fixture_cache(f'[microarchitecture_options.DWAYS]\nvalues = {choices}\n'))
        record = Components().load(self.fixture_cache('[microarchitecture_options.DWAYS]\nvalues = [1, 2]\n'
                                                      'default = 2\n'))
        self.assertIn('`define PRISM_DCACHE_DWAYS 2\n', dcache.configuration(record, 'fixture'))

    def test_geometry_requires_powers_of_two_whole_beats_and_a_tag_bit(self):
        options = ('[microarchitecture_options.DIDX_W]\nrange = [1, 30]\n'
                   '[microarchitecture_options.DWAYS]\nrange = [1, 16]\n'
                   '[microarchitecture_options.DLINE_BYTES]\nrange = [1, 256]\n')
        for values, message in (('DIDX_W = 2\nDWAYS = 3\nDLINE_BYTES = 16\n', 'DWAYS=3: must be a power of two'),
                                ('DIDX_W = 2\nDWAYS = 2\nDLINE_BYTES = 4\n', 'DLINE_BYTES=4: must be a power'),
                                ('DIDX_W = 2\nDWAYS = 2\nDLINE_BYTES = 24\n', 'DLINE_BYTES=24: must be a power'),
                                ('DIDX_W = 28\nDWAYS = 2\nDLINE_BYTES = 16\n', 'at least one tag bit')):
            with self.subTest(values=values), self.assertRaisesRegex(ValueError, message):
                Components().load(self.fixture_cache(options, values))
        with self.assertRaisesRegex(ValueError, 'DWAYS=True: must be a power of two'):
            dcache.geometry({'DIDX_W': 2, 'DWAYS': True, 'DLINE_BYTES': 16}, 'fixture')
        self.assertEqual(dcache.geometry({'DLINE_BYTES': 16}, 'fixture'), (None, None, 16))
        record = Components().load(self.fixture_cache(options, 'DIDX_W = 27\nDWAYS = 8\nDLINE_BYTES = 16\n'))
        self.assertEqual(dcache.geometry(record['microarchitecture'], 'fixture'), (27, 8, 16))
        self.assertEqual(dcache.line_bytes(record, 'fixture', 'data'), 16)
        self.assertIsNone(dcache.line_bytes({**record, 'capabilities': {'allocates_lines': False}}, 'fixture', 'data'))

    def test_coherent_cache_line_must_match_the_fabric_line(self):
        cache = {'interfaces': {'coherent': 'bus'}, 'microarchitecture': {'DIDX_W': 3, 'DLINE_BYTES': 32},
                 'microarchitecture_options': {'DIDX_W': {'range': [1, 27]}, 'DLINE_BYTES': {'values': [16, 32]}}}
        fabric = {'interfaces': {'coherent': 'bus'}, 'capabilities': {'coherent_line_bytes': 16}}
        with self.assertRaisesRegex(ValueError, 'DLINE_BYTES=32 differs from the 16-byte coherent line'):
            dcache.check_coherent_line(cache, 'cache', fabric, 'fabric')
        with self.assertRaisesRegex(ValueError, 'must declare capabilities.coherent_line_bytes'):
            dcache.check_coherent_line(cache, 'cache', {'interfaces': {'coherent': 'bus'}}, 'fabric')
        with self.assertRaisesRegex(ValueError, 'DLINE_BYTES=32 differs from the 16-byte coherent line'):
            dcache.check_coherent_line(cache, 'cache',
                                       {'interfaces': {}, 'capabilities': {'snooped_master_beats': True,
                                                                           'coherent_line_bytes': 16}}, 'fabric')
        dcache.check_coherent_line({**cache, 'microarchitecture': {'DIDX_W': 3, 'DLINE_BYTES': 16}},
                                   'cache', fabric, 'fabric')
        flexible = {**fabric, 'capabilities': {'coherent_line_bytes': 16, 'coherent_line_sizes': [16, 32]}}
        self.assertEqual(dcache.check_coherent_line(cache, 'cache', flexible, 'fabric'), 32)
        self.assertIn('PRISM_COHERENCE_LINE_BYTES 32', dcache.coherence_configuration(32, flexible, 'fabric'))
        self.assertIn('PRISM_COHERENCE_LINE_BYTES 16', dcache.coherence_configuration(None, flexible, 'fabric'))
        for supported in (True, [16, 24], [32]):
            malformed = {**fabric, 'capabilities': {'coherent_line_bytes': 16, 'coherent_line_sizes': supported}}
            with self.subTest(supported=supported), self.assertRaisesRegex(ValueError, 'coherent line sizes'):
                dcache.coherence_configuration(None, malformed, 'fabric')
        # A private fabric or a cache without a coherent port has no line contract.
        dcache.check_coherent_line(cache, 'cache', {'interfaces': {}}, 'fabric')
        dcache.check_coherent_line({**cache, 'interfaces': {}}, 'cache', fabric, 'fabric')
        # Every supplied coherent fabric declares the line its supplied coherent caches use.
        for parent, record, channel, _ in cache_options():
            if channel == 'data' and record.get('interfaces', {}).get('coherent'):
                for path in sorted((ROOT / 'source/memory_fabrics').glob('*/fabric.toml')):
                    selected = Components().load(path)
                    with self.subTest(cache=parent, fabric=path):
                        dcache.check_coherent_line(record, parent, selected, path)

    def test_storage_regions_must_hold_whole_cache_lines(self):
        from types import SimpleNamespace
        options = {'DIDX_W': {'range': [1, 27]}, 'DLINE_BYTES': {'values': [16, 64]}}
        data = {'microarchitecture': {'DIDX_W': 3, 'DLINE_BYTES': 64}, 'microarchitecture_options': options}
        instruction = {'microarchitecture': {'IIDX_W': 3, 'ILINE_BYTES': 32},
                       'microarchitecture_options': {'IIDX_W': {'range': [1, 28]}, 'ILINE_BYTES': {'values': [32]}}}
        memory = {'rom_base': 0, 'rom_bytes': 4096, 'ram_base': 0x80000000, 'ram_bytes': 65536}
        layout = SimpleNamespace(memory_path='map.toml', memory=dict(memory),
                                 cache_components={'data': ('data.toml', 'data_cache', data),
                                                   'instruction': ('i.toml', 'instruction_cache', instruction)})
        dcache.check_memory(layout)
        for key, value, message in (('ram_bytes', 65536 + 32, 'ram_bytes=65568: must be a multiple of the 64-byte data'),
                                    ('ram_base', 0x80000020, 'ram_base=2147483680: must be a multiple of the 64-byte'),
                                    ('rom_bytes', 4096 + 16, 'rom_bytes=4112: must be a multiple of the 32-byte instruction')):
            layout.memory = {**memory, key: value}
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, message):
                dcache.check_memory(layout)
        # A nonallocating transport places no line requirement on storage.
        layout.memory = {**memory, 'ram_bytes': 65536 + 8, 'rom_bytes': 4096 + 8}
        layout.cache_components = {'data': ('d.toml', 'data_cache', {**data, 'capabilities': {'allocates_lines': False}})}
        dcache.check_memory(layout)

    @unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
    def test_defaults_and_changed_values_compile_in_simulation_and_synthesis_views(self):
        for parent, record, channel, ranges in cache_contexts():
            defaults = geometry(record, ranges)
            changed = changed_geometry(record, ranges)
            packages = [Path(file).stem for file in record['files'] if file.endswith('_uarch_pkg.vh')]
            if len(packages) != 1 or not changed:
                continue
            package = packages[0]
            for values, cache in ((defaults, parent), (changed, self.variant(parent, **changed))):
                with self.subTest(cache=parent, values=values):
                    selected = self.layout(parent, record, channel, cache)
                    probe = self.root / 'geometry.sv'
                    probe.write_text(f'`include "{package}.vh"\nmodule geometry;\n' +
                        ''.join(f'localparam int {key} = {package}::{key};\n' for key in values) + 'endmodule\n')
                    for defines in ([], ['-DSYNTHESIS']):
                        xml = self.root / 'geometry.xml'
                        result = subprocess.run(['verilator', '--xml-only', '--xml-output', str(xml),
                            *defines, *selected.verilator_flags(), '--top-module', 'geometry', str(probe)],
                            cwd=ROOT, capture_output=True, text=True)
                        self.assertEqual(result.returncode, 0, result.stderr)
                        document = ET.parse(xml)
                        for key, expected in values.items():
                            constant = document.find(f"./netlist/module/var[@name='{key}']/const")
                            self.assertIsNotNone(constant, key)
                            self.assertEqual(int(constant.get('name').split('h')[1], 16), expected, key)

    def test_changed_values_reach_tool_flags_audit_and_each_build_identity(self):
        for parent, record, channel, ranges in cache_contexts():
            for key, value in changed_geometry(record, ranges).items():
                with self.subTest(cache=parent, key=key):
                    cache = self.variant(parent)
                    selected = self.layout(parent, record, channel, cache)
                    first_layout_key = selected.digest()
                    first_synthesis_key = implementation.digest([*selected.files, *selected.manifests], {})
                    audit = deepcopy(selected.tile_checks)
                    cache = self.variant(parent, **{key: value})
                    selected = self.layout(parent, record, channel, cache)
                    self.assertNotEqual(first_layout_key, selected.digest())
                    self.assertNotEqual(first_synthesis_key,
                                        implementation.digest([*selected.files, *selected.manifests], {}))
                    self.assertEqual(selected.tile_checks, audit)
                    header = selected.generated / ('icache_config.vh' if channel == 'instruction' else 'dcache_config.vh')
                    self.assertIn(header, selected.files)
                    self.assertIn(f'_{key} {value}\n', header.read_text())
                    self.assertEqual(selected.include_dirs[0], selected.generated)
                    self.assertEqual(selected.xsim_flags()[:2], ['-i', str(selected.generated)])
                    command = lint.lint(selected, run=lambda *args, **kwargs: None)
                    for include in record['include_dirs']:
                        self.assertLess(command.index('-I' + str(selected.generated)),
                                        command.index('-I' + str(parent.parent / include)))
                    for scope in ('tile', 'cpu', 'soc'):
                        for source in record['entrypoints'][channel + '_cache']['files']:
                            self.assertIn(parent.parent / source, selected.synthesis_sources(scope))
                    # Header contents participate independently of the manifest in the model key.
                    model = self.root / (parent.parent.name + key)
                    model.mkdir()
                    bench = self.root / 'probe.sv'
                    bench.write_text('module probe; endmodule\n')
                    (model / 'simulate').touch()
                    (model / 'Vprobe__ver.d').write_text(f'{model}/Vprobe.cpp : {bench} {header}\n')
                    command = ['verilator', '--Mdir', str(model)]
                    with patch.object(artifacts, 'tool_identity', return_value=b'tools'), \
                            patch.object(artifacts, 'execute') as execute:
                        artifacts.compile_model(command, model / 'build.log')
                        first_model_key = (model / 'inputs.sha256').read_text()
                        artifacts.compile_model(command, model / 'build.log')
                        self.assertEqual(execute.call_count, 1)
                        header.write_text(header.read_text() + '// fingerprint probe\n')
                        artifacts.compile_model(command, model / 'build.log')
                        self.assertEqual(execute.call_count, 2)
                        self.assertNotEqual(first_model_key, (model / 'inputs.sha256').read_text())

    def test_standalone_and_test_tile_use_the_selected_manifest_values(self):
        for parent, record, channel, ranges in cache_contexts():
            values = changed_geometry(record, ranges)
            name = parent.parent.name
            with self.subTest(cache=parent):
                cache = self.variant(parent, **values)
                header_name = 'icache_config.vh' if channel == 'instruction' else 'dcache_config.vh'
                model = self.root / name / 'standalone'
                probe = self.root / 'probe_tb.sv'
                probe.write_text('module probe_tb; endmodule\n')
                with patch.object(artifacts, 'compile_model') as compiler:
                    component_tests.compile_bench(cache, probe, model, entrypoint=channel + '_cache')
                inputs = compiler.call_args.kwargs['inputs']
                self.assertIn(model / 'generated' / header_name, inputs)
                self.assertIn(cache, inputs)
                observed = []
                with patch.object(component_tests, 'run_tile_benches',
                                  side_effect=lambda layout, output: observed.append(layout)), \
                        patch.object(artifacts, 'session', return_value=nullcontext()):
                    component_tests.run_tile_component(cache, Components().load(cache), self.root / name / 'context')
                selected = observed[0]
                for key, value in values.items():
                    for header in (model / 'generated' / header_name, selected.generated / header_name):
                        self.assertIn(f'_{key} {value}\n', header.read_text())

    @unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
    def test_mixed_slots_keep_private_instruction_and_data_geometry_packages(self):
        source = soc_text(ARRAY_SOC)
        supplied_tile = Path(tomllib.loads(source)['tile'])
        tile_data, core = load_tile(supplied_tile)
        fixture_tile = self.root / 'tile.toml'
        bindings = {}
        expected = [{}, {}]
        packages = []
        for channel in ('data', 'instruction'):
            key = channel + '_cache'
            path = (supplied_tile.parent / tile_data[key]).resolve()
            record = Components().load(path)
            ranges = {key: option['range'] for key, option in record['microarchitecture_options'].items()
                      if 'range' in option}
            expected[0][channel] = changed_geometry(record, ranges)
            expected[1][channel] = geometry(record, ranges)
            bindings[key] = self.variant(path, **expected[0][channel])
            package, = (Path(file).stem for file in record['files'] if file.endswith('_uarch_pkg.vh'))
            packages.append(package)
        fixture_tile.write_text('name = "geometry"\n' +
                                ''.join(f'{key} = {json.dumps(str(value))}\n'
                                        for key, value in {'core': core, **bindings}.items()))
        text, count = re.subn(r'^tile = .*\n|^num_tiles = .*\n', '', source, flags=re.M)
        self.assertEqual(count, 2)
        soc = self.root / 'array.toml'
        soc.write_text('tiles = ' + json.dumps([str(fixture_tile), str(supplied_tile)]) + '\n' + text)
        self.assertNotEqual(expected[0]['data']['DLINE_BYTES'], expected[1]['data']['DLINE_BYTES'])
        with self.assertRaisesRegex(ValueError, r'Slot 1:.*DLINE_BYTES=.*differs from the .* other coherent caches'):
            Layout(soc, build_root=self.root / 'array')

        # Set count and ways may vary while both allocating caches use the same line size.
        expected[0]['data']['DLINE_BYTES'] = expected[1]['data']['DLINE_BYTES']
        data_path = (supplied_tile.parent / tile_data['data_cache']).resolve()
        self.variant(data_path, **expected[0]['data'])
        selected = Layout(soc, build_root=self.root / 'array')
        for child, channels in zip(selected.tiles, expected):
            for channel, values in channels.items():
                prefix = 'd' if channel == 'data' else 'i'
                header = (child.generated / f'{prefix}cache_config.vh').read_text()
                for key, value in values.items():
                    self.assertIn(f'PRISM_{prefix.upper()}CACHE_{key} {value}\n', header)
        isolated = (selected.generated / 'tile_1.sv').read_text()
        for package in packages:
            self.assertIn('package prism_slot1_' + package + ';', isolated)

        # A nonallocating first slot shares the later allocating slot's snoop payload width.
        other_line = changed_geometry(Components().load(data_path), {})['DLINE_BYTES']
        self.variant(data_path, DLINE_BYTES=other_line)
        transport = transport_for(core, 'data')
        cacheless = self.root / 'cacheless_tile.toml'
        cacheless.write_text(f'name = "cacheless_fixture"\ncore = {json.dumps(str(core))}\n'
                             f'data_cache = {json.dumps(str(transport))}\n'
                             f'instruction_cache = {json.dumps(str(transport_for(core, "instruction")))}\n')
        soc.write_text('tiles = ' + json.dumps([str(cacheless), str(fixture_tile)]) + '\n' + text)
        selected = Layout(soc, build_root=self.root / 'array')
        for child in selected.tiles:
            header = child.generated / 'coherence_config.vh'
            self.assertIn(f'PRISM_COHERENCE_LINE_BYTES {other_line}', header.read_text())

    @unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
    def test_switching_a_system_soc_between_one_tile_and_an_array_matches_fresh_builds(self):
        text = soc_text(ARRAY_SOC)
        supplied = Path(tomllib.loads(text)['tile'])
        tile, core = load_tile(supplied)
        # The one-tile SoC changes the core's integer settings and both caches' geometry.
        record = Components().load(core)
        original = {name: value for name, value in record.get('microarchitecture', {}).items()
                    if type(value) is int}
        choices = integer_choices(record)
        changed = {}
        for name, value in original.items():
            if name in choices:
                changed[name] = next((other for other in choices[name] if other != value), value)
            else:
                # Doubling preserves power-of-two sizes. At the upper bound,
                # halve instead and stay within the declared range.
                option = record.get('microarchitecture_options', {}).get(name, {})
                low, high = option.get('range', (0, 2**31 - 1))
                changed[name] = value * 2 if value * 2 <= high else max(low, value // 2)
        self.assertNotEqual(original, changed)
        bindings = {'core': self.variant(core, **changed)}
        # Both cache packages may declare the same setting with different values.
        original = {None: original}
        changed = {None: changed}
        for key in ('data_cache', 'instruction_cache'):
            path = (supplied.parent / tile[key]).resolve()
            record = Components().load(path)
            ranges = {name: option['range'] for name, option in record['microarchitecture_options'].items()
                      if 'range' in option}
            values = changed_geometry(record, ranges)
            bindings[key] = self.variant(path, **values)
            package, = (Path(file).stem for file in record['files'] if file.endswith('_uarch_pkg.vh'))
            original[package] = {name: geometry(record, ranges)[name] for name in values}
            changed[package] = values
        variant = self.root / 'tile.toml'
        variant.write_text('name = "changed"\n' + ''.join(f'{key} = {json.dumps(str(path))}\n'
                                                           for key, path in bindings.items()))

        def edit(text, **keys):
            for key, value in keys.items():
                text, count = re.subn(rf'^{key} = .*$', f'{key} = {json.dumps(value)}', text, flags=re.M)
                self.assertEqual(count, 1, key)
            return text

        array = edit(text, boot_service=False)
        scalar = edit(array, tile=str(variant), fabric=str(fixture_input('scalar', 'fabric')), num_tiles=1)
        soc = self.root / 'soc.toml'
        spec = System((SoC('mcu', str(soc), 'cpu', 'cpu'),), (Clock('cpu'),))

        def hardware(manifest, output, synthesis):
            soc.write_text(manifest)
            selected = SystemLayout(spec, output=output, synthesis=synthesis)
            return '\n'.join(path.read_text() for path in selected.sources)

        for synthesis in (False, True):
            view = self.root / ('synthesis' if synthesis else 'simulation')
            fresh = {manifest: hardware(manifest, view / name, synthesis)
                     for name, manifest in (('array', array), ('scalar', scalar))}
            # The marked trial adds a line to every header of earlier builds, so any
            # header that a build reads without writing it shows up in the hardware.
            for marked in (False, True):
                output = view / f'switched-{marked}'
                for step, (manifest, settings) in enumerate(((scalar, changed), (array, original), (scalar, changed))):
                    with self.subTest(synthesis=synthesis, marked=marked, step=step):
                        switched = hardware(manifest, output, synthesis)
                        self.assertEqual(switched.count('STALE_HEADER'), 0)
                        for package, values in settings.items():
                            body = switched
                            if package:
                                body, = re.findall(rf'\bpackage\s+\w*{package}\s*;(.*?)\bendpackage\b',
                                                   switched, re.S)
                            self.assertEqual({name: re.findall(rf"\b{name} = (?:32'sd)?(\d+)\s*;", body)
                                              for name in values},
                                             {name: [str(value)] for name, value in values.items()}, package)
                        self.assertTrue(switched == fresh[manifest], 'hardware differs from a fresh build')
                    if marked:
                        for header in output.rglob('*.*vh'):
                            header.write_text(header.read_text() + 'STALE_HEADER\n')

    def test_cycle_limit_grows_with_data_cache_sets_and_respects_explicit_override(self):
        data_caches = [(parent, record) for parent, record, channel, ranges in cache_contexts()
                       if channel == 'data' and 'DIDX_W' in ranges]
        self.assertTrue(data_caches)
        parent, record = data_caches[0]
        baseline = self.layout(parent, record, 'data', self.variant(parent, DIDX_W=3))
        larger = self.layout(parent, record, 'data', self.variant(parent, DIDX_W=10))
        self.assertEqual(dcache.extra_scan_cycles(None), 0)
        self.assertEqual(dcache.extra_scan_cycles(baseline), 0)
        self.assertEqual(dcache.extra_scan_cycles(larger), (1 << 10) - dcache.BASELINE_SETS)
        self.assertEqual(dcache.cycle_limit(20_000, baseline), 20_000)
        self.assertEqual(dcache.cycle_limit(20_000, larger), 20_000 + (1 << 10) - dcache.BASELINE_SETS)
        self.assertEqual(dcache.cycle_limit(20_000, larger, explicit=12_345), 12_345)

        # A multitile layout uses the largest data-cache set count across its slots.
        from types import SimpleNamespace
        array_layout = SimpleNamespace(multitile=True, tiles=[baseline, larger])
        self.assertEqual(dcache.extra_scan_cycles(array_layout), (1 << 10) - dcache.BASELINE_SETS)

        # Uncached data transports add no scan margin.
        uncached_layout = SimpleNamespace(
            multitile=False,
            cache_components={'data': (parent, 'data_cache', {'capabilities': {'allocates_lines': False},
                                                              'microarchitecture': {'DIDX_W': 10},
                                                              'microarchitecture_options': {'DIDX_W': {'range': [1, 27]}}})},
        )
        self.assertEqual(dcache.extra_scan_cycles(uncached_layout), 0)

        # Program runners add the margin to manifest defaults and keep explicit MAX_CYCLES.
        bench_source = self.root / 'fixture_tb.sv'
        bench_source.write_text('module fixture_tb; endmodule\n')
        bench = Bench(bench_source, manifest=self.root / 'fixture_tb.toml', top='fixture_tb')
        case = {'name': 'prog', 'max_cycles': 20_000, 'programs': []}
        recorded = []

        class Recorder:
            def python(self, script, *arguments, config=None):
                recorded.append(arguments)

        bench_cases.run_case(bench, case, larger, self.root / 'out-default', action=Recorder())
        bench_cases.run_case(bench, case, larger, self.root / 'out-explicit', max_cycles=9_999, action=Recorder())
        self.assertEqual(recorded[0][recorded[0].index('--max-cycles') + 1],
                         20_000 + (1 << 10) - dcache.BASELINE_SETS)
        self.assertEqual(recorded[1][recorded[1].index('--max-cycles') + 1], 9_999)


if __name__ == '__main__':
    unittest.main()
