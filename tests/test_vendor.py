"""Check manifest-driven vendor inputs from fixture submodules.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_vendor
"""
from contextlib import contextmanager, nullcontext, redirect_stdout
import io
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import tomllib
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

from scripts import workflow
from scripts.build import component_tests, implementation, system_tests, test_inventory, vendor
from scripts.build.components import Components
from scripts.build.isolation import rename_units
from scripts.build.layout import Layout
from scripts.build.system import Clock, SoC, System, SystemLayout
from scripts.build.system_platform import Board, ClockSource, render_board
from tests.component_inputs import ComponentFixture
from tests.soc_inputs import ROOT, fixture_board, fixture_input, fixture_path, fixture_tile, soc_text


class VendorSourceTests(unittest.TestCase):
    """Exercise the pinned-source checks and preparation of independent vendor builds."""

    def setUp(self):
        temporary = self.enterContext(tempfile.TemporaryDirectory())
        self.root = Path(temporary) / 'project'
        self.root.mkdir()
        self.upstream = Path(temporary) / 'upstream'
        self.upstream.mkdir()
        self.git(self.root, 'init', '-q')
        self.git(self.upstream, 'init', '-q')
        self.hdl = self.upstream / 'src/rtl'
        self.hdl.mkdir(parents=True)
        (self.hdl / 'headers').mkdir()
        (self.hdl / 'headers/params.svh').write_text('`define FIXTURE_VALUE 1\n')
        (self.hdl / 'unit.sv').write_text('module upstream_unit; endmodule\n')
        (self.hdl / 'build.f').write_text('file unit.sv\ninclude ignored\n')
        self.commit(self.upstream, 'Pinned source')

        self.core_path = self.root / 'components/first/core.toml'
        self.core_path.parent.mkdir(parents=True)
        self.core_path.write_text('name = "first_import"\n' + self.vendor_table())
        self.checkout = self.core_path.parent / 'chip'
        self.generated = self.root / 'generated'

    @staticmethod
    def vendor_table(selection='file_list = "build.f"'):
        return f'''
[vendor]
submodule = "chip"
hdl = "src/rtl"
include_dirs = [".", "headers"]
{selection}
'''

    @staticmethod
    def git(directory, *args):
        return subprocess.check_output(['git', '-C', str(directory), *args], text=True).strip()

    def commit(self, directory, message):
        self.git(directory, 'add', '.')
        self.git(directory, '-c', 'user.name=Test', '-c', 'user.email=test@example.com',
                 '-c', 'commit.gpgsign=false', 'commit', '-qm', message)

    def install(self, checkout):
        self.git(self.root, '-c', 'protocol.file.allow=always', 'submodule', 'add', '-q',
                 str(self.upstream), str(checkout.relative_to(self.root)))

    def prepare(self, core_path=None):
        core_path = core_path or self.core_path
        self.generated.mkdir(exist_ok=True)
        layout = SimpleNamespace(core_path=core_path, core=Components().load(core_path),
                                 generated=self.generated, include_dirs=[], manifests=[])
        layout.files = layout.vendor_files = vendor.prepare(layout)
        return layout

    def test_missing_checkout_has_install_instructions(self):
        absent = vendor.missing_checkout(self.core_path, Components().load(self.core_path))
        self.assertIn(str(self.checkout), absent)
        self.assertIn('git submodule update --init', absent)
        with self.assertRaises(FileNotFoundError) as error:
            self.prepare()
        self.assertEqual(str(error.exception), absent)

    def test_missing_commit_fails_with_checkout_present(self):
        self.install(self.checkout)
        missing_commit = '1' * len(self.git(self.checkout, 'rev-parse', 'HEAD'))
        relative = self.checkout.relative_to(self.root)
        self.git(self.root, 'update-index', '--cacheinfo', f'160000,{missing_commit},{relative}')
        self.assertIsNone(vendor.missing_checkout(self.core_path, Components().load(self.core_path)))
        with self.assertRaisesRegex(ValueError, f'pinned commit {missing_commit}'):
            self.prepare()

    def test_checkout_must_be_indexed_as_a_submodule(self):
        self.git(self.root, 'clone', '-q', str(self.upstream), str(self.checkout))
        with self.assertRaisesRegex(ValueError, 'pinned Git submodule in the parent index'):
            self.prepare()

    def test_build_uses_pinned_tree_and_rejects_unexpected_copies(self):
        self.install(self.checkout)
        hdl = self.checkout / 'src/rtl'
        (hdl / 'unit.sv').write_text('module later_unit; endmodule\n')
        (hdl / 'later.svh').write_text('// tracked after the pin\n')
        self.commit(self.checkout, 'Move HEAD past pin')
        (hdl / 'unit.sv').write_text('module dirty_unit; endmodule\n')
        (hdl / 'local.svh').write_text('// untracked\n')

        copies = self.generated / 'vendor/first_import'
        for _ in range(2):
            layout = self.prepare()
            self.assertEqual(sorted(path.name for path in copies.iterdir()), ['build.f', 'headers', 'unit.sv'])
            self.assertEqual(layout.files, [copies / 'unit.sv'])
            self.assertEqual(layout.include_dirs, [copies, copies / 'headers'])
            for name, source in (('unit.sv', b'module upstream_unit; endmodule\n'),
                                 ('build.f', b'file unit.sv\ninclude ignored\n'),
                                 ('headers/params.svh', b'`define FIXTURE_VALUE 1\n')):
                self.assertEqual((copies / name).read_bytes(), source)
            self.assertTrue({self.core_path, copies / 'build.f',
                             copies / 'headers/params.svh'} <= set(layout.manifests))

        temporary = copies / 'headers/.params.svh.12345.tmp'
        temporary.write_bytes(b'partial')
        self.prepare()
        self.assertEqual(temporary.read_bytes(), b'partial')

        (copies / 'headers/unlisted.svh').write_text('// outside the pin\n')
        with self.assertRaisesRegex(ValueError, 'unexpected vendor build input'):
            self.prepare()

    def test_file_list_accepts_bare_paths_and_rejects_unpinned_paths(self):
        listing = self.hdl / 'build.f'
        listing.write_text('# Upstream units\n\nunit.sv\n')
        self.commit(self.upstream, 'List bare source path')
        self.install(self.checkout)
        self.assertEqual(self.prepare().files, [self.generated / 'vendor/first_import/unit.sv'])

        (self.checkout / 'src/rtl/build.f').write_text('unit.sv\nmissing.sv\n')
        self.commit(self.checkout, 'List absent source')
        self.git(self.root, 'add', str(self.checkout))
        with self.assertRaisesRegex(ValueError, 'names an unpinned file: missing.sv'):
            self.prepare()

    def install_second_core(self):
        """Add a vendored core whose copies the production Layout writes."""
        component = ComponentFixture(self.root)
        core_path = component.component / 'core.toml'
        with core_path.open('a') as manifest:
            manifest.write('''
[vendor]
submodule = "chip"
hdl = "."
files = ["src/rtl/unit.sv"]
include_dirs = ["src/rtl/headers"]
''')
        self.install(core_path.parent / 'chip')
        return component

    def test_second_core_has_its_own_layout(self):
        self.install(self.checkout)
        self.prepare()

        layout = self.install_second_core().layout(build_root=self.root / 'second-layout')
        copy = layout.generated / 'vendor/width_fixture/src/rtl/unit.sv'
        self.assertEqual(layout.vendor_files, [copy])
        self.assertIn(copy, layout.synthesis_sources('tile'))
        self.assertIn(copy.parent / 'headers', layout.include_dirs)
        self.assertEqual(copy.read_bytes(), b'module upstream_unit; endmodule\n')

    def vendored_system(self):
        """Compose two SoCs whose cores have different names and their own checkouts of one
        upstream commit, and one SoC without upstream sources."""
        self.unit = '''`include "params.svh"
`include "sub/options.svh"
module upstream_unit(output wire value);
`ifdef FIXTURE_FEATURE
    assign value = 1;
`else
    assign value = `FIXTURE_VALUE ^ `FIXTURE_OPTION;
`endif
endmodule
'''
        for name, text in (('unit.sv', self.unit), ('headers/sub/options.svh', '`define FIXTURE_OPTION 1\n'),
                           ('priority/unused.svh', '// keeps the directory in the pinned tree\n')):
            (self.hdl / name).parent.mkdir(exist_ok=True)
            (self.hdl / name).write_text(text)
        self.commit(self.upstream, 'Include nested headers')
        component = self.install_second_core().component
        self.install(component / 'other')
        tile = component / 'fixture_tile.sv'
        core = component / 'core.toml'
        # Give the tile the SoC assembly's parameters and coherence port, and an upstream instance.
        for path, anchor, replacement in (
                (tile, '`include "cache_fabric_if.vh"\n',
                 '`include "cache_fabric_if.vh"\n`include "coherent_bus_if.vh"\n'),
                (tile, '#(parameter int CORE_ID = 0) (\n',
                 '#(parameter int CORE_ID = 0, HART_ID = 0, RESET_PC = 0) (\n    coherent_bus_if.cache coherent,\n'),
                (tile, '    assign halted = &ready;\n',
                 '    wire value;\n    upstream_unit native(.value(value));\n    assign halted = &ready;\n'),
                (core, '["src/rtl/headers"]', '["src/rtl/priority", "src/rtl/headers"]')):
            text = path.read_text()
            self.assertEqual(text.count(anchor), 1)
            path.write_text(text.replace(anchor, replacement))
        manifest = core.read_text().split('\n[vendor]\n')[0]
        (component / 'variant.toml').write_text('extends = "core.toml"\nname = "variant"\n\n'
                                                '[vendor]\nsubmodule = "other"\n')
        self.assertEqual(manifest.count('name = "width_fixture"'), 1)
        (component / 'plain.toml').write_text(manifest.replace('"width_fixture"', '"plain"'))
        tile = (component / 'tile.toml').read_text()
        self.assertEqual(tile.count('"core.toml"'), 1)
        config = self.root / 'configs/fixture.toml'
        socs = [SoC('left', str(config), 'cpu', 'cpu')]
        for instance, name in (('plain', 'plain'), ('right', 'variant')):
            (component / f'{name}-tile.toml').write_text(tile.replace('"core.toml"', f'"{name}.toml"'))
            path = config.with_name(f'{name}.toml')
            path.write_text(f'extends = "fixture.toml"\nname = "{name}"\n'
                            f'tile = "../source/core_tiles/width_fixture/{name}-tile.toml"\n')
            socs.append(SoC(instance, str(path), 'cpu', 'cpu'))
        return component, System(tuple(socs), (Clock('cpu'),)), Board(fixture_board(), (ClockSource('cpu', 100),))

    @contextmanager
    def changed(self, component, upstream=(), files=(), checkouts=('chip', 'other')):
        """Pin changed upstream files and write other files; restore both on exit."""
        pins = {name: self.git(component / name, 'rev-parse', 'HEAD') for name in checkouts}
        files = dict(files)
        saved = {path: path.read_bytes() if path.exists() else None for path in files}
        try:
            for checkout in checkouts if upstream else ():
                for name, text in dict(upstream).items():
                    path = component / checkout / 'src/rtl' / name
                    path.parent.mkdir(exist_ok=True)
                    path.write_bytes(text.encode('latin-1'))
                self.commit(component / checkout, 'Change upstream files')
                self.git(self.root, 'add', str(component / checkout))
            for path, text in files.items():
                path.write_text(text)
            yield
        finally:
            for name, pin in pins.items():
                self.git(component / name, 'checkout', '-q', pin)
                self.git(self.root, 'add', str(component / name))
            for path, content in saved.items():
                if content is None:
                    path.unlink(missing_ok=True)
                else:
                    path.write_bytes(content)

    @unittest.skipUnless(shutil.which(os.environ.get('VERILATOR', 'verilator')), 'Verilator unavailable')
    def test_system_compiles_one_unmodified_copy_for_all_socs(self):
        component, spec, board = self.vendored_system()
        # The SoC without upstream sources borrows this fixture's tile, so it is not elaborated here.
        spec = System((spec.socs[0], spec.socs[2]), spec.clocks)
        output = self.root / 'system'
        copy = 'left/layout/generated/vendor/width_fixture/src/rtl'
        selected = SystemLayout(spec, output=output)
        unit = selected.generated / copy / 'unit.sv'
        self.assertEqual(unit.read_bytes(), self.unit.encode())
        self.assertEqual([path for path in selected.sources if path.name == 'unit.sv'], [unit])
        for name in ('left', 'right'):
            isolated = (selected.generated / name / 'isolated.sv').read_text()
            self.assertIn(f'module soc_{name}_fixture_tile ', isolated)
            self.assertIn(' upstream_unit native(', isolated)
            self.assertNotRegex(isolated, r'module \w*upstream_unit')

        # The inventory's elaboration needs the upstream headers and finds the module under its own name.
        with redirect_stdout(io.StringIO()):
            warnings = test_inventory.report_system(selected, output / 'inventory')
        self.assertIn('WARN no dedicated benches for pinned third-party modules (width_fixture; 1 modules)', warnings)
        self.assertIn(f'upstream_unit ({unit})\n', (output / 'inventory/modules.txt').read_text())

        with patch('scripts.build.system.load_system', return_value=('fixture', spec, board, [])), \
                patch.object(workflow, 'system_output', return_value=output), \
                patch.object(workflow, 'Action') as action:
            workflow.lint('lint', self.root / 'fixture-system.toml', 'system', {})
        lint = action.return_value.__enter__.return_value.run.call_args.args[0]

        def simulate():
            with patch.object(system_tests.artifacts, 'session', nullcontext), \
                    patch.object(system_tests.artifacts, 'store') as store, \
                    patch.object(system_tests.artifacts, 'compile_model', side_effect=InterruptedError) as build, \
                    self.assertRaises(InterruptedError):
                store.return_value.bind.return_value = output / 'model'
                system_tests.run_cases(spec, selected.layouts, board, ['reset'], output,
                                       SimpleNamespace(record={'commands': []}))
            return build.call_args.args[0], build.call_args.kwargs['inputs']
        command, inputs = simulate()
        case = output / 'reset/generated/sim' / copy
        for words, source in ((lint, unit), (command, case / 'unit.sv')):
            for directory in ('priority', 'headers'):
                self.assertIn(f'-I{source.parent / directory}', words)
            self.assertEqual([str(word) for word in words].count(str(source)), 1)
        self.assertIn(case / 'unit.sv', inputs)
        with self.subTest('upstream directories precede the bench directories'):
            directories = [word for word in command if str(word).startswith('-I')]
            self.assertEqual(directories[:2], [f'-I{case / name}' for name in ('priority', 'headers')])
        with self.subTest('a new header that takes priority changes the model inputs'):
            key = implementation.digest(inputs, {})
            with self.changed(component, {'priority/sub/options.svh': '`define FIXTURE_OPTION 0\n'}):
                self.assertNotEqual(implementation.digest(simulate()[1], {}), key)

        def synthesis():
            hardware = SystemLayout(spec, output=output, synthesis=True, board=board)
            rendered = render_board(hardware, board)
            return hardware, rendered, implementation.digest(rendered['synthesis_inputs'], {})
        hardware, rendered, key = synthesis()
        copies = hardware.generated / copy
        tcl = rendered['synthesis_tcl'].read_text()
        self.assertIn(f'set_property include_dirs [list {{{copies / "priority"}}} {{{copies / "headers"}}}] '
                      '[current_fileset]\n', tcl)
        self.assertIn(f'read_verilog -sv {{{copies / "unit.sv"}}}\n', tcl)
        self.assertEqual(tcl.count('unit.sv}'), 1)
        self.assertIn(str(copies / 'headers/params.svh'), workflow.descriptor_inputs([], hardware, rendered))
        with self.changed(component, {'headers/params.svh': '`define FIXTURE_VALUE 0\n'}):
            self.assertNotEqual(synthesis()[2], key)

    @unittest.skipUnless(shutil.which(os.environ.get('VERILATOR', 'verilator')), 'Verilator unavailable')
    def test_system_rejects_upstream_sources_that_compile_differently(self):
        component, spec, _ = self.vendored_system()
        core, variant = component / 'fixture_core.sv', component / 'variant.toml'
        assembly = self.root / fixture_input('scalar', 'assembly').relative_to(ROOT)
        # The assembly follows the upstream sources in a SoC's compilation order.
        later = assembly.parent / Components().load(assembly)['entrypoints']['soc']['files'][0]
        self.assertTrue(later.resolve().is_relative_to(self.root.resolve()))
        context = 'upstream and Prism sources use macros or headers from each other'
        names = 'Prism and upstream sources declare the same design units: '
        feature = {variant: variant.read_text() + '\n[integration]\ndefines = ["FIXTURE_FEATURE"]\n',
                   core: '`include "tile_selection.vh"\n' + core.read_text()}
        spaces = self.unit.replace('= 1;', '= ^"A  B";').replace('= `FIXTURE_VALUE ^ `FIXTURE_OPTION;', '= ^"A B";')
        package = '`ifndef NESTED\n`define NESTED\n`define FIXTURE_OPTION 1\npackage upstream_pkg; endpackage\n`endif\n'
        cases = [
            ('Prism macro in one SoC', 'right: ' + context, {}, feature, {}),
            ('Prism macro adds a space to a string', 'right: ' + context, {'unit.sv': spaces}, feature, {}),
            ('Prism header replaces an upstream header', 'left: ' + context, {},
             {component / 'params.svh': '`define FIXTURE_VALUE 0\n'}, {}),
            ('header only in a Prism directory',
             r'(?s)left: upstream sources must preprocess by themselves.*native_config\.svh',
             {'unit.sv': '`include "native_config.svh"\n' + self.unit}, {component / 'native_config.svh': ''}, {}),
            ('upstream macro changes a later Prism source', 'left: ' + context, {},
             {later: later.read_text() + '`ifdef FIXTURE_VALUE\nmodule fixture_extra; endmodule\n`endif\n'}, {}),
            ('nested package that Prism and upstream include', names + 'upstream_pkg',
             {'headers/sub/options.svh': package}, {core: '`include "sub/options.svh"\n' + core.read_text()}, {}),
            ('nested package that only Prism includes', names + 'upstream_pkg',
             {'headers/sub/extra.svh': '`define MAKE(name) package name; endpackage\n`MAKE(upstream_pkg)\n'},
             {core: '`include "sub/extra.svh"\n' + core.read_text()}, {}),
            ('two active units', 'left: upstream sources repeat design units: upstream_unit',
             {'unit.sv': self.unit + 'module upstream_unit; endmodule\n'}, {}, {}),
            ('two units active only with --timing', 'left: upstream sources repeat design units: upstream_unit',
             {'unit.sv': self.unit + '`ifdef VERILATOR_TIMING\nmodule upstream_unit; endmodule\n`endif\n'}, {}, {}),
        ]
        # The SoC without upstream sources shares fixture_core.sv but has no upstream include
        # directory, so it joins only the cases that use its names.
        pair = System((spec.socs[0], spec.socs[2]), spec.clocks)
        cases = [(pair, *case) for case in cases]
        cases += [(spec, f'upstream unit named {unit}', names + unit,
                   {'unit.sv': self.unit + f'module {unit}; endmodule\n'}, {}, {})
                  for unit in ('soc_plain_fixture_core', 'prism_instance_plain', 'prism_system')]
        for index, (system, label, message, upstream, files, options) in enumerate(cases):
            with self.subTest(label), self.changed(component, upstream, files, **options), \
                    self.assertRaisesRegex(ValueError, message):
                SystemLayout(system, output=self.root / f'system{index}')

        bridge = self.root / 'bridge.sv'
        bridge.write_text('module upstream_unit; endmodule\n')
        with self.subTest('bridge unit'), self.assertRaisesRegex(ValueError, names + 'upstream_unit'), \
                patch('scripts.build.system_uart.validate', return_value=({}, {}, [bridge], [])):
            SystemLayout(spec, output=self.root / 'bridged')
        # Only one copy of the unit is active, and its text is not UTF-8.
        exclusive = ('`ifdef FIXTURE_FEATURE\nmodule upstream_unit; endmodule\n`else\n' +
                     self.unit.replace('endmodule', 'initial $display("\xe9");\nendmodule') + '`endif\n')
        with self.subTest('exclusive copies are accepted'), self.changed(component, {'unit.sv': exclusive}):
            SystemLayout(spec, output=self.root / 'exclusive')

    def clashing_trees(self):
        """Commit two upstream versions that declare the same module, macro, header and package names.

        Version n drives value n + 1. Return the commits, oldest first."""
        commits = []
        for index in range(2):
            for name, text in (
                    ('headers/params.svh', f'// Header notice {index}\n`define FIXTURE_VALUE {index + 1} // value\n'),
                    ('unit.sv', f'''// Licence notice {index}
`include "params.svh"
`default_nettype none
package upstream_pkg; localparam int VALUE = `FIXTURE_VALUE; endpackage
module upstream_leaf(output wire [3:0] upstream_unit);
    assign upstream_unit = upstream_pkg::VALUE + 0;
endmodule
module upstream_unit(output wire [3:0] value);
    // synthesis translate_off
    initial $display("upstream_unit");
    // synthesis translate_on
`ifdef SYNTHESIS
    wire [{index}:0] synthesis_only = 0;
`endif
    upstream_leaf #() upstream_leaf (.upstream_unit(value)); // same instance and module name
endmodule
''')):
                (self.hdl / name).write_text(text)
            self.commit(self.upstream, f'Version {index}')
            commits.append(self.git(self.upstream, 'rev-parse', 'HEAD'))
        return commits

    def array_tiles(self, commits):
        """Write one coherent tile per commit, whose core instantiates that commit's upstream_unit."""
        tile = tomllib.loads(fixture_tile('coherent_pair').read_text())
        core_path = fixture_tile('coherent_pair', 'core')
        record = Components().load(core_path)
        entry = record['entrypoints']['tile']
        files = [str(core_path.parent / file) for file in entry['files']]
        tiles = []
        for index, commit in enumerate(commits):
            directory = self.root / f'tiles/{index}'
            directory.mkdir(parents=True)
            self.install(directory / 'chip')
            self.git(directory / 'chip', 'checkout', '-q', commit)
            self.git(self.root, 'add', str(directory / 'chip'))
            (directory / 'vendored_tile.sv').write_text(f'''`include "cache_fabric_if.vh"
`include "coherent_bus_if.vh"
`include "datapath_report_if.vh"
module vendored_tile #(parameter int CORE_ID = 0, HART_ID = 0, parameter logic [31:0] RESET_PC = 0) (
    input logic clk, n_rst, soft_irq, timer_irq, external_irq,
    cache_fabric_if cache_bus, coherent_bus_if.cache coherent, datapath_report_if.producer report,
    output logic halted, flushed
);
    wire [3:0] value;
    upstream_unit upstream_unit (.value(value));
    initial $display("%0d", upstream_unit.upstream_leaf.upstream_unit);
    {entry["top"]} #(.CORE_ID(CORE_ID), .HART_ID(HART_ID), .RESET_PC(RESET_PC)) tile (.*);
endmodule
''')
            (directory / 'core.toml').write_text(f'''extends = {json.dumps(str(core_path))}
name = "vendored{index}"

[vendor]
submodule = "chip"
hdl = "src/rtl"
files = ["unit.sv"]
include_dirs = ["headers"]

[entrypoints.tile]
top = "vendored_tile"
files = {json.dumps([*files, "vendored_tile.sv"])}
''')
            caches = ''.join(f'{key} = {json.dumps(str(fixture_tile("coherent_pair", key)))}\n'
                             for key in ('instruction_cache', 'data_cache') if tile[key])
            (directory / 'tile.toml').write_text(f'name = "vendored{index}"\ncore = "core.toml"\n{caches}')
            tiles.append(directory / 'tile.toml')
        return tiles

    def array_manifest(self, name, tiles):
        text, count = re.subn(r'(?m)^(tile|num_tiles|boot_service) = .*\n', '',
                              soc_text(fixture_path('coherent_pair')))
        self.assertEqual(count, 3)
        path = self.root / f'{name}.toml'
        path.write_text(f'tiles = {json.dumps(list(map(str, tiles)))}\nboot_service = false\n{text}')
        return path

    def verilate(self, *arguments):
        result = subprocess.run([os.environ.get('VERILATOR', 'verilator'), '--timing', '-Wno-fatal', '-Wno-WIDTH',
                                 *map(str, arguments)], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)

    def upstream_values(self, sources, include_dirs, units):
        """Simulate one instance of each unit after sources and return the values that they drive."""
        directory = Path(self.enterContext(tempfile.TemporaryDirectory()))
        instances = ''.join(f'    wire [3:0] value{index};\n    {unit} unit{index} (.value(value{index}));\n'
                            f'    initial #1 $display("value %0d", value{index});\n'
                            for index, unit in enumerate(units))
        # The implicit net compiles only while default_nettype is wire.
        (directory / 'probe.sv').write_text('module child(input wire a); endmodule\n'
                                            f'module probe;\n    child implicit (.a(undeclared));\n{instances}endmodule\n')
        self.verilate('--binary', '--top-module', 'probe', '--Mdir', directory / 'model', '-o', 'simulate',
                      *['-I' + str(path) for path in include_dirs], *sources, directory / 'probe.sv')
        output = subprocess.check_output([directory / 'model/simulate'], text=True)
        return [int(value) for value in re.findall(r'^value (\d+)$', output, re.M)]

    @unittest.skipUnless(shutil.which(os.environ.get('VERILATOR', 'verilator')), 'Verilator unavailable')
    def test_tile_array_compiles_each_distinct_upstream_tree_once(self):
        first, second = self.clashing_trees()
        tiles = self.array_tiles([first, second, first])
        # Slot 0 has no upstream sources, so the first tree is slot 1's.
        selected = Layout(self.array_manifest('mixed', [fixture_tile('coherent_pair'), *tiles]),
                          build_root=self.root / 'mixed')
        native, renamed = selected.vendor_files
        self.assertEqual(native, selected.tiles[1].vendor_files[0])
        pinned = subprocess.check_output(['git', '-C', str(self.upstream), 'show', f'{first}:src/rtl/unit.sv'])
        self.assertEqual(native.read_bytes(), pinned)
        self.assertEqual(renamed, selected.generated / 'vendor/vendored1/upstream1.sv')
        text = renamed.read_text()
        for line in ('// Licence notice 1', '// Header notice 1', '// synthesis translate_off',
                     'module prism_upstream1_upstream_unit(output wire [3:0] value);',
                     'prism_upstream1_upstream_leaf #() upstream_leaf (.upstream_unit(value)); '
                     '// same instance and module name',
                     'assign upstream_unit = prism_upstream1_upstream_pkg::VALUE + 0;',
                     'initial $display("upstream_unit");'):
            # The file holds a simulation view and a SYNTHESIS view.
            self.assertEqual(text.count(line), 2, line)
        self.assertEqual(text.count('synthesis_only'), 1)
        for slot, prefix in ((1, ''), (2, 'prism_upstream1_'), (3, '')):
            tile = (selected.generated / f'tile_{slot}.sv').read_text()
            self.assertEqual(tile.count(f' {prefix}upstream_unit upstream_unit (.value(value));'), 2)
        for scope in ('cpu', 'soc'):
            self.assertEqual(selected.synthesis_sources(scope)[:2], [native, renamed])
        for flags in ((), ('-DSYNTHESIS', '-UVERILATOR')):
            self.verilate('--lint-only', *flags, *selected.verilator_flags(), '--top-module', 'cpu_synthesis_top',
                          *selected.synthesis_sources('cpu'))
        units = ('upstream_unit', 'prism_upstream1_upstream_unit')
        self.assertEqual(self.upstream_values(selected.vendor_files, selected.vendor_include_dirs, units), [1, 2])
        with redirect_stdout(io.StringIO()):
            warnings = test_inventory.report(selected, self.root / 'inventory')
        for core in ('vendored0', 'vendored1'):
            self.assertIn(f'WARN no dedicated benches for pinned third-party modules ({core}; 2 modules)', warnings)

        with self.subTest('an upstream module cannot replace a shared memory primitive'):
            primitive = next(iter(selected.memory_primitives().values()))
            chip = tiles[1].parent / 'chip'
            (chip / 'src/rtl/unit.sv').write_text(f'module {primitive}; endmodule\n')
            self.commit(chip, 'Declare a primitive')
            self.git(self.root, 'add', str(chip))
            with self.assertRaisesRegex(ValueError, f'declare the same design units: {primitive}$'):
                Layout(selected.config_path, build_root=self.root / 'replaced')
        with self.subTest('slots with one tree share its unmodified copy'):
            uniform = Layout(self.array_manifest('uniform', tiles[::2]), build_root=self.root / 'uniform')
            self.assertEqual(uniform.vendor_files, uniform.tiles[0].vendor_files)
            self.assertEqual(uniform.vendor_files[0].read_bytes(), pinned)
            self.assertFalse((uniform.generated / 'vendor').exists())
            self.assertNotIn('prism_upstream', (uniform.generated / 'tile_1.sv').read_text())

    @unittest.skipUnless(shutil.which(os.environ.get('VERILATOR', 'verilator')), 'Verilator unavailable')
    def test_system_names_each_distinct_upstream_tree_once(self):
        first, second = self.array_tiles(self.clashing_trees())
        # The right array numbers the trees in the opposite order to the system.
        socs = [SoC(name, str(self.array_manifest(name, tiles)), 'cpu', 'cpu')
                for name, tiles in (('left', (first,)), ('right', (second, first)))]
        spec = System(tuple(socs), (Clock('cpu'),))
        expected = {'left': ['', ''], 'right': ['1', '1', '']}
        for synthesis in (False, True):
            with self.subTest(synthesis=synthesis):
                selected = SystemLayout(spec, output=self.root / 'system', synthesis=synthesis)
                sources = selected.sources[:2]
                self.assertEqual(sources, [selected.layouts['left'].tiles[0].vendor_files[0],
                                           selected.generated / 'vendor/vendored1/upstream1.sv'])
                for name, prefixes in expected.items():
                    # Slot 0 also appears as the unused native tile that supplies shared types.
                    isolated = (selected.generated / name / 'isolated.sv').read_text()
                    self.assertEqual(re.findall(r'\b(?:prism_upstream(\d)_)?upstream_unit upstream_unit ', isolated),
                                     prefixes)
                self.assertEqual(sources[1].read_text().count('synthesis_only'), int(synthesis))
                self.verilate('--lint-only', *(('-DSYNTHESIS',) if synthesis else ()), *selected.verilator_flags(),
                              '--top-module', 'prism_system', *selected.sources)
        units = ('upstream_unit', 'prism_upstream1_upstream_unit')
        self.assertEqual(self.upstream_values(sources, selected.include_dirs, units), [1, 2])
        with redirect_stdout(io.StringIO()):
            warnings = test_inventory.report_system(selected, self.root / 'inventory')
        for index in range(2):
            self.assertIn('WARN no dedicated benches for pinned third-party modules '
                          f'(vendored{index}; 2 modules)', warnings)

    @unittest.skipUnless(shutil.which(os.environ.get('VERILATOR', 'verilator')), 'Verilator unavailable')
    def test_any_difference_between_vendor_inputs_makes_a_second_tree(self):
        component, spec, _ = self.vendored_system()
        variant = component / 'variant.toml'
        other = {'checkouts': ('other',)}
        cases = [
            ('module', {'unit.sv': 'module upstream_unit(output wire value); endmodule\n'}, {}, other),
            ('header', {'headers/params.svh': '`define FIXTURE_VALUE 0\n'}, {}, other),
            ('search order', {},
             {variant: variant.read_text() + 'include_dirs = ["src/rtl/headers", "src/rtl/priority"]\n'}, {}),
        ]
        for index, (label, upstream, files, options) in enumerate(cases):
            with self.subTest(label), self.changed(component, upstream, files, **options):
                selected = SystemLayout(spec, output=self.root / f'system{index}')
                self.assertEqual(selected.sources[1], selected.generated / 'vendor/variant/upstream1.sv')
                self.assertIn(' prism_upstream1_upstream_unit native(',
                              (selected.generated / 'right/isolated.sv').read_text())

    @unittest.skipUnless(shutil.which(os.environ.get('VERILATOR', 'verilator')), 'Verilator unavailable')
    def test_renamed_copies_keep_comments_and_macros(self):
        unit = '''// Licence \xe9
// ASCII box \\
`define ONE 1 // one
`define SUM(x, y) (x /* first */ \\
    + y) // tail \\
    + `ONE
/* two
   lines */
module upstream_unit(output wire [3:0] value);
    assign value = `SUM(1 /* argument */, `ONE);
    initial $display("%s:%0d // `ONE", `__FILE__, `__LINE__);
endmodule // end
'''
        component, spec, _ = self.vendored_system()
        with self.changed(component, {'unit.sv': unit}, checkouts=('other',)):
            selected = SystemLayout(spec, output=self.root / 'system')
            copy = selected.sources[1]
            content = copy.read_bytes()
            SystemLayout(spec, output=self.root / 'system')
            self.assertEqual(copy.read_bytes(), content)
        text = content.decode('latin-1')
        for part in ('// Licence \xe9\n', '// ASCII box \\', '/* first */', '/* argument */', '/* two\n   lines */',
                     'endmodule // end\n', f'{selected.layouts["right"].vendor_root}/src/rtl/unit.sv", 11);',
                     '"%s:%0d // `ONE"'):
            self.assertIn(part, re.sub(r'[ \t]+(?=\n)', '', text).replace(',11', ', 11').replace(',  ', ', '))
        self.assertEqual(self.upstream_values([copy], [], ['prism_upstream1_upstream_unit']), [3])

    def test_renaming_leaves_other_uses_of_a_unit_name(self):
        source = '''module foo import pkg::*; #(parameter W = 1)(input wire bar, input foo, bus.mp b); // foo
    bar #(.foo(1)) bar (.foo(foo), .bar(bar.foo));
    always @(foo or bar) if (foo) bar <= #foo x;
    assign #foo y = foo;
    if (x) begin : foo
        foo foo [1:0] (.*);
    end : foo
    bar u ();
    case (x) 1: foo e (); endcase
    assign z = c ? foo : \\foo + 8'hfoo + pkg::foo + bus.mp;
    initial $display("foo");
endmodule : foo
'''
        expected = '''module N_foo import N_pkg::*; #(parameter W = 1)(input wire bar, input foo, N_bus.mp b); // foo
    N_bar #(.foo(1)) bar (.foo(foo), .bar(bar.foo));
    always @(foo or bar) if (foo) bar <= #foo x;
    assign #foo y = foo;
    if (x) begin : foo
        N_foo foo [1:0] (.*);
    end : foo
    N_bar u ();
    case (x) 1: N_foo e (); endcase
    assign z = c ? foo : \\foo + 8'hfoo + N_pkg::foo + bus.mp;
    initial $display("foo");
endmodule : N_foo
'''
        self.assertEqual(rename_units(source, {name: 'N_' + name for name in ('foo', 'bar', 'pkg', 'bus')}), expected)

    def test_rebuild_restores_a_copy_that_differs_only_in_line_endings(self):
        component = self.install_second_core()
        build = self.root / 'second-layout'
        copy = component.layout(build_root=build).generated / 'vendor/width_fixture/src/rtl/unit.sv'
        pinned = b'module upstream_unit; endmodule\n'
        copy.write_bytes(pinned.replace(b'\n', b'\r\n'))
        component.layout(build_root=build)
        self.assertEqual(copy.read_bytes(), pinned)

    def test_copies_keep_bytes_that_are_not_utf8(self):
        source = b'// \xe9\nmodule upstream_unit; endmodule\n'
        (self.hdl / 'unit.sv').write_bytes(source)
        self.commit(self.upstream, 'Use Latin-1 in a comment')
        self.install(self.checkout)
        for _ in range(2):
            self.assertEqual(self.prepare().files[0].read_bytes(), source)

    def test_inherited_vendor_paths_stay_relative_to_their_declaring_manifest(self):
        self.install(self.checkout)
        variant = self.root / 'variant.toml'
        variant.write_text('extends = "components/first/core.toml"\nname = "variant"\n')
        layout = self.prepare(variant)
        self.assertEqual(layout.files, [self.generated / 'vendor/variant/unit.sv'])
        self.assertEqual(layout.files[0].read_bytes(), b'module upstream_unit; endmodule\n')

    def test_vendor_schema_rejects_ambiguous_invalid_and_unknown_fields(self):
        cases = [
            (self.vendor_table('files = ["unit.sv"]\nfile_list = "build.f"'), 'exactly one of file_list or files'),
            (self.vendor_table('files = ["../unit.sv"]'), 'path within its pinned directory'),
            (self.vendor_table('files = ["unit.sv"]\nunknown = true'), 'unknown key \'vendor.unknown\''),
            (self.vendor_table('files = ["unit.sv"]\npatch = "adjust.py"'), 'unknown key \'vendor.patch\''),
            ('\nvendor = "chip/src/rtl"\n', 'vendor must be a table'),
        ]
        for table, error in cases:
            with self.subTest(table=table):
                self.core_path.write_text('name = "first_import"\n' + table)
                with self.assertRaisesRegex(ValueError, error):
                    Components().load(self.core_path)

    def contexts(self):
        tile = self.core_path.parent / 'tile.toml'
        tile.write_text('name = "first_tile"\ncore = "core.toml"\ninstruction_cache = false\ndata_cache = false\n')
        soc = self.core_path.parent / 'soc.toml'
        soc.write_text('name = "first_soc"\ntile = "tile.toml"\n')
        system = self.core_path.parent / 'fixture-system.toml'
        system.write_text('''name = "imports"

[clocks]
cpu = 50

[socs.left]
manifest = "soc.toml"
clock = "cpu"
peripheral_clock = "cpu"

[socs.right]
manifest = "soc.toml"
clock = "cpu"
peripheral_clock = "cpu"

[board]
platform = "fixture"
''')
        return system

    def test_component_and_system_skip_before_layout_when_checkout_missing(self):
        system = self.contexts()
        record = {**Components().load(self.core_path), 'test_tile': 'tile.toml'}
        remedy = vendor.missing_checkout(self.core_path, record)
        with patch('scripts.build.layout.Layout') as layout, redirect_stdout(io.StringIO()):
            selected, skipped = component_tests.tile_component_layout(self.core_path, record, self.generated)
        layout.assert_not_called()
        self.assertIsNone(selected)
        self.assertEqual(len(skipped), 1)
        self.assertIn(remedy, skipped[0])

        action = SimpleNamespace(record={})
        with patch.object(system_tests, 'missing', return_value=[]), \
                patch.object(system_tests, 'Layout') as layout, redirect_stdout(io.StringIO()):
            self.assertIsNone(system_tests.test_inputs(system, self.generated, action))
        layout.assert_not_called()
        self.assertEqual(action.record['skipped'], [remedy])

    def test_system_runner_uses_same_manifest_for_checkout_and_arguments(self):
        system = self.contexts()
        runner = self.core_path.parent / 'check.py'
        runner.write_text('')
        record = {'test_runners': [{'script': runner.name, 'system': system.name}]}
        action = SimpleNamespace(environment={}, run=Mock())
        component_tests.validate(self.core_path, record)
        with redirect_stdout(io.StringIO()):
            skipped = component_tests.run_runners(self.core_path, record, self.generated, action)
        self.assertEqual(len(skipped), 1)
        self.assertIn(str(self.checkout), skipped[0])
        action.run.assert_not_called()

        self.install(self.checkout)
        with patch.object(component_tests.artifacts, 'session', return_value=nullcontext()), \
                redirect_stdout(io.StringIO()):
            self.assertEqual(component_tests.run_runners(self.core_path, record, self.generated, action), [])
        self.assertEqual(action.run.call_args.args[0][1:4], [runner, '--system', str(system)])
