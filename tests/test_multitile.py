"""Check tile-array validation, sources, hart IDs, coherent wiring and metadata.

Covers tiles lists and repeated tiles, slots with different cores, generated
module isolation and shared types, and 1/2/7-tile elaboration. Benches under
source/memory_fabrics/atomic_snoop/tb check transport.
Run: PYTHONPATH=.:verification python3 -m unittest tests.test_multitile
"""
from copy import deepcopy
import contextlib
import io
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch
import xml.etree.ElementTree as ET

from scripts.build import manifests
from scripts.build.components import Components
from scripts.build.layout import Layout
from scripts.build.multitile import module_sources
from scripts.build.software import target_description
from tests.soc_inputs import fixture_board, fixture_input, fixture_path, fixture_tile, soc_text
from tests.source_gate import require_socs
from tests.tile_inputs import transport_for

ROOT = Path(__file__).resolve().parents[1]
COHERENT_TILE = fixture_tile('coherent_pair')
TILES_LIST = re.compile(r'^tiles = \[[^\[\]]*\]\n', re.M)


class MultitileTests(unittest.TestCase):
    """Verify tile-array composition, per-slot settings and shared software limits."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix='prism-multitile-')
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.text = soc_text(fixture_path('coherent_pair'))
        tile = f'tile = {json.dumps(str(COHERENT_TILE))}\n'
        count = 'num_tiles = 2\n'
        self.assertEqual(self.text.count(tile), 1)
        self.assertEqual(self.text.count(count), 1)
        self.text = self.text.replace(tile, 'tiles = ' + json.dumps([str(COHERENT_TILE)] * 2) + '\n').replace(count, '')
        self.assertEqual(len(TILES_LIST.findall(self.text)), 1)

    def manifest(self, tiles=None, *, head='', text=None, name='soc'):
        """Write a relocated copy with its tiles list replaced by tiles (paths) or head (TOML lines)."""
        text = self.text if text is None else text
        if tiles is not None or head:
            listed = ''.join(f'  {json.dumps(str(path))},\n' for path in tiles or ())
            text = TILES_LIST.sub(lambda _: (f'tiles = [\n{listed}]\n' if tiles is not None else '') + head, text)
        path = self.root / f'{name}.toml'
        path.write_text(text)
        return path

    def selected(self, path=None, name='layout'):
        return Layout(path or self.manifest(), build_root=self.root / name)

    def test_irq_controller_hart_capacity_matches_configuration_boundary(self):
        controller = fixture_input('coherent_pair', 'peripherals', 'irq', 'component')
        original = Components.load

        for limit in (2, 1):
            def load(components, path, active=()):
                data = original(components, path, active)
                if Path(path).resolve() == controller:
                    return {**data, 'max_harts': limit}
                return data

            with self.subTest(limit=limit), patch.object(Components, 'load', load):
                if limit == 2:
                    selected = self.selected(name='at-limit')
                    self.assertEqual(selected.config['num_tiles'], 2)
                else:
                    with self.assertRaisesRegex(ValueError, 'IRQ controller supports at most 1 harts; requested 2'):
                        self.selected(name='over-limit')

    def test_dual_tiles_resolve_independently_with_shared_memory(self):
        selected = self.selected()
        self.assertTrue(selected.multitile)
        self.assertEqual(selected.config['num_tiles'], 2)
        tile = manifests.load(COHERENT_TILE, manifests.TILE)
        path = (COHERENT_TILE.parent / tile['data_cache']).resolve()
        cache, _ = manifests.load_inherited(path, manifests.COMPONENT, ())
        expected = cache['microarchitecture'].get('COHERENCE_PROTOCOL',
                                                  cache['microarchitecture_options']['COHERENCE_PROTOCOL'].get('default'))
        self.assertEqual([record['hart_id'] for record in selected.tile_records], [0, 1])
        self.assertTrue(all(tile.memory['ram_bytes'] == selected.memory['ram_bytes'] for tile in selected.tiles))
        self.assertEqual([record['coherence'] for record in selected.tile_records], [cache['capabilities']['coherence']] * 2)
        self.assertEqual([record['coherence_protocol'] for record in selected.tile_records], [expected] * 2)
        for record in selected.tile_records:
            self.assertEqual(Path(record['data_cache']), path)
            for source in cache['entrypoints']['data_cache']['files']:
                self.assertIn(str((path.parent / source).resolve()), record['sources'])
        text = (selected.generated / 'tile_cluster.sv').read_text()
        self.assertIn('coherent_bus_if.cache coherent[NUM_HARTS]', text)
        self.assertEqual(text.count('.coherent(coherent),'), 2)
        self.assertIn('.coherent(coherent[1])', text)
        # Each slot runs on its own clock and reset, which cpu.sv crosses to the fabric.
        self.assertIn('input logic [NUM_HARTS-1:0] clk', text)
        self.assertIn('.clk(clk[1]), .n_rst(n_rst[1])', text)
        self.assertIn('.timer_irq(timer_irq[1]), .external_irq(external_irq[1])', text)
        fabric_top = selected.fabric['entrypoints']['fabric']['top']
        self.assertNotIn(f'{fabric_top} ', text)
        self.assertEqual([record['coherent_interface'] for record in selected.tile_records],
                         [cache['interfaces']['coherent']] * 2)
        header = (selected.generated / 'tile_selection.vh').read_text()
        self.assertEqual(header.count('`define PRISM_TILE_ARRAY'), 1)
        self.assertIn('`define PRISM_NUM_HARTS 2', header)
        self.assertEqual(header.count('`define PRISM_MULTI_HART'), 1)
        description = target_description(selected)
        self.assertEqual(description['tiles'], selected.tile_records)
        self.assertEqual(json.loads((selected.generated / 'software-target.json').read_text())['hart_count'], 2)
        self.assertEqual(json.loads((selected.generated / 'tiles.json').read_text()), selected.tile_records)
        for record in selected.tile_records:
            self.assertEqual(record['cache_capabilities']['coherence'], cache['capabilities']['coherence'])
            self.assertEqual(record['cache_capabilities']['coherence_protocol'], expected)
        generated = {p for p in selected.synthesis_sources('cpu')
                     if p.is_relative_to(selected.generated) and p.name.startswith('tile_') and p.stem != 'tile_cluster'}
        self.assertEqual(len(generated), 2)

    def test_synthesis_scopes_are_independent(self):
        selected = self.selected()
        cpu = selected.synthesis_sources('cpu')
        selected.synthesis_sources('soc')
        self.assertEqual(selected.synthesis_sources('cpu'), cpu)

    def test_default_single_tile_stays_scalar(self):
        selected = Layout(fixture_path('scalar'), build_root=self.root / 'scalar')
        self.assertFalse(selected.multitile)
        self.assertNotIn('PRISM_TILE_ARRAY', (selected.generated / 'tile_selection.vh').read_text())
        self.assertNotIn('tiles', target_description(selected))
        array_fabric = fixture_input('coherent_pair', 'fabric')
        record = Components().load(array_fabric)
        sources = {(array_fabric.parent / path).resolve() for path in record['entrypoints']['fabric']['files']}
        self.assertFalse(sources.intersection(selected.synthesis_sources('soc')))

    def test_software_stack_reservation_scales_with_harts(self):
        from scripts.build.software import runtime_profile
        from scripts.software_target import export, read_target
        selected = self.selected()
        exported = self.root / 'sdk'
        target = export(selected.memory_path, selected.software_target['compiler']['march'],
                        exported, selected_layout=selected)
        self.assertEqual(target['hart_count'], 2)
        self.assertEqual(read_target(exported / 'software-target.json')['hart_count'], 2)
        self.assertIn('NUM_HARTS = 2;', (exported / 'memory.ld').read_text())
        self.assertIn('PRISM_HART_COUNT 0x00000002', (exported / 'prism_memory_map.h').read_text())
        self.assertIn('prism_wake_hart', (exported / 'trap.h').read_text())
        self.assertIn('msip_clear', (exported / 'prism_memory_map.h').read_text())
        runtime = self.root / 'large-stack.toml'
        text = (ROOT / 'boot/runtime.toml').read_text()
        anchor = 'stack_bytes = 2048'
        self.assertEqual(text.count(anchor), 1)
        runtime.write_text(text.replace(anchor, 'stack_bytes = 32768'))
        with self.assertRaisesRegex(ValueError, 'stack_bytes'):
            runtime_profile(selected, runtime)
        with self.assertRaisesRegex(ValueError, 'stack_bytes'):
            export(selected.memory_path, 'rv32i', self.root / 'oversize',
                   selected_layout=selected, runtime=runtime)

    def test_no_controller_ties_per_hart_software_levels_low(self):
        text = self.text
        start = text.index('[peripherals.irq]')
        end = text.index('[peripherals.', start + 1)
        text = text[:start] + text[end:]
        # Every external route needs the controller; the timer input bypasses it.
        text, disabled = re.subn(r'(?m)^\[peripherals\.(?:uart|gpio_a|pwm|spi)\]$', r'\g<0>\ninterrupt = false', text)
        self.assertEqual(disabled, 4)
        selected = self.selected(self.manifest(text=text))
        bank = (selected.generated / 'soc_peripherals.sv').read_text()
        self.assertIn("assign machine_software_irq = '0;", bank)

    def test_inherited_tiles_keep_the_parent_path_base(self):
        parent = self.manifest()
        text = parent.read_text()
        for tile in (COHERENT_TILE,):
            anchor = json.dumps(str(tile))
            self.assertEqual(text.count(anchor), 2)
            text = text.replace(anchor, json.dumps(os.path.relpath(tile, parent.parent)))
        parent.write_text(text)
        child = self.root / 'child/soc.toml'
        child.parent.mkdir()
        child.write_text('extends = "../soc.toml"\nname = "inherited"\n')
        selected = self.selected(child)
        self.assertEqual(selected.config_files, [parent, child])
        self.assertEqual([record['tile'] for record in selected.tile_records],
                         list(map(str, (COHERENT_TILE, COHERENT_TILE))))
        self.assertTrue(all(path in selected.manifests for path in (parent, child)))

    def test_repeated_tile_and_count_compose_on_the_array_fabric(self):
        head = f'tile = {json.dumps(str(COHERENT_TILE))}\nnum_tiles = 3\n'
        selected = self.selected(self.manifest(head=head))
        self.assertEqual(selected.config['num_tiles'], 3)
        self.assertEqual([record['hart_id'] for record in selected.tile_records], [0, 1, 2])
        self.assertEqual([record['coherent_interface'] for record in selected.tile_records], ['prism_coherent_bus_v1'] * 3)

    def test_tiles_list_validation(self):
        tile_line = f'tile = {json.dumps(str(COHERENT_TILE))}\n'
        anchor = TILES_LIST.search(self.text)[0]
        self.assertEqual(self.text.count(anchor), 1)
        cases = {
            'empty': self.manifest([], name='empty'),
            'with tile': self.manifest(text=self.text.replace(anchor, tile_line + anchor), name='tile'),
            'with count': self.manifest(text=self.text.replace(anchor, 'num_tiles = 4\n' + anchor), name='count'),
            'not a path': self.manifest(text=self.text.replace(anchor, 'tiles = [4]\n'), name='number'),
        }
        for label, path in cases.items():
            with self.subTest(label=label), self.assertRaisesRegex(ValueError, 'tiles'):
                Layout(path, build_root=self.root / 'invalid')
        fabric = json.dumps(str(fixture_input('coherent_pair', 'fabric')))
        scalar = json.dumps(str(fixture_input('scalar', 'fabric')))
        self.assertEqual(self.text.count(fabric), 1)
        path = self.manifest(text=self.text.replace(fabric, scalar), name='scalar_fixture')
        with self.assertRaisesRegex(ValueError, 'requires a tile-array fabric'):
            Layout(path, build_root=self.root / 'direct-build')

    def test_cluster_composes_different_cores_and_rejects_scalar_scopes(self):
        mixed = self.selected(self.manifest([COHERENT_TILE, fixture_tile('cacheless')], name='mixed'),
                              name='mixed-build')
        slots = mixed.tiles
        self.assertNotEqual(*(record['core_name'] for record in mixed.tile_records))
        header = (mixed.generated / 'tile_selection.vh').read_text()
        self.assertIn(f"`define PRISM_CORE_EXTENSIONS 26'h{slots[0].extensions & slots[1].extensions:07x}\n", header)
        for hart, slot in enumerate(slots):
            self.assertIn(f"`define PRISM_SLOT{hart}_EXTENSIONS 26'h{slot.extensions:07x}\n", header)
        self.assertEqual(mixed.extensions, slots[0].extensions & slots[1].extensions)
        self.assertEqual(mixed.core['name'], '+'.join(record['core_name'] for record in mixed.tile_records))
        selected = self.selected()
        for scope in ('core', 'tile'):
            with self.assertRaisesRegex(ValueError, 'cluster'):
                selected.synthesis_sources(scope)

    def test_report_lanes_follow_the_widest_slot(self):
        from tests.component_inputs import ComponentFixture

        # Attach explicit channel contracts so the array composer accepts the
        # synthetic tiles. They publish distinct records without issuing memory requests.
        caches = {channel: fixture_tile('cacheless', channel + '_cache')
                  for channel in ('instruction', 'data')}
        tiles = []
        for slot, lanes in enumerate((1, 2)):
            fixture = ComponentFixture(self.root / f'fixture{slot}', retirement_lanes=lanes)
            core = fixture.component / 'core.toml'
            source = core.read_text()
            marker = '[interfaces]\n'
            self.assertEqual(source.count(marker), 1)
            ports = {channel: Components().load(path)['interfaces'][channel]
                     for channel, path in caches.items()}
            ports['coherent'] = Components().load(caches['data'])['interfaces']['coherent']
            core.write_text(source.replace(marker, marker + ''.join(
                f'{channel} = {json.dumps(contract)}\n' for channel, contract in ports.items())))
            tile = fixture.component / 'tile.toml'
            source = tile.read_text()
            for channel, path in caches.items():
                marker = f'{channel}_cache = false'
                self.assertEqual(source.count(marker), 1)
                source = source.replace(marker, f'{channel}_cache = {json.dumps(str(path))}')
            tile.write_text(source)
            tiles.append(tile)

        # These fixtures implement only the fabric and report paths.
        source, count = re.subn(r'^boot_service = .*$', 'boot_service = false', self.text, flags=re.M)
        self.assertEqual(count, 1)
        mixed = self.selected(self.manifest(tiles, text=source, name='lanes'), name='lanes-build')
        uniform = self.selected(self.manifest([tiles[0]] * 2, text=source, name='uniform'), name='uniform-build')
        self.assertEqual([slot.core['capabilities']['retirement_lanes'] for slot in mixed.tiles], [1, 2])
        self.assertEqual(mixed.core['capabilities']['retirement_lanes'], 2)
        self.assertIn('`define PRISM_RETIREMENT_LANES 2\n', (mixed.generated / 'tile_selection.vh').read_text())
        self.assertIn('`define PRISM_RETIREMENT_LANES 1\n', (uniform.generated / 'tile_selection.vh').read_text())

        bench = self.root / 'mixed_report_probe.sv'
        bench.write_text("""`include "tile_selection.vh"
`include "datapath_report_pkg.vh"
module mixed_report_probe;
    import datapath_report_pkg::*;
    localparam int LANES = `PRISM_RETIREMENT_LANES;
    localparam int W = $bits(retirement_t);
    logic clk = 0;
    logic n_rst = 0;
    logic [`PRISM_NUM_HARTS*LANES*W-1:0] retired;

    always #5 clk = !clk;

    cpu_synthesis_top cpu (
        .clk(clk), .n_rst(n_rst), .soft_irq(1'b0), .timer_irq(1'b0), .external_irq(1'b0),
        .memory_valid(), .memory_operation(), .memory_address(), .memory_write_data(), .memory_mask(),
        .memory_complete(1'b0), .memory_error(1'b0), .memory_read_data('0), .halted(), .retired(retired)
    );

    initial begin
        repeat (2) begin
            @(negedge clk);
        end
        n_rst = 1;
        for (int cycle = 0; cycle < 3; cycle++) begin
            @(negedge clk);
            for (int hart = 0; hart < 2; hart++) begin
                for (int lane = 0; lane < LANES; lane++) begin
                    retirement_t expected;
                    expected = '0;
                    if (lane < hart + 1) begin
                        expected.valid = 1'b1;
                        expected.order = 64'(cycle * (hart + 1) + lane);
                        expected.pc = (32'(hart) << 24) + (32'(expected.order) << 2);
                    end
                    if (retired[(hart*LANES + lane)*W +: W] !== expected) begin
                        $fatal(1, "Hart %0d lane %0d cycle %0d: got %h expected %h", hart, lane, cycle,
                            retired[(hart*LANES + lane)*W +: W], expected);
                    end
                end
            end
        end
        $display("PASS mixed_report_probe");
        $finish;
    end
endmodule
""")
        result = subprocess.run(['verilator', '--binary', '--timing', '--assert', '-Wno-fatal', '-j', '2',
                                 *mixed.verilator_flags(), '--top-module', 'mixed_report_probe',
                                 '--Mdir', str(self.root / 'model'), '-o', 'simulate',
                                 *map(str, mixed.synthesis_sources('cpu')), str(bench)],
                                capture_output=True, text=True, timeout=600)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        result = subprocess.run([str(self.root / 'model/simulate')], capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('PASS mixed_report_probe', result.stdout)

    def test_parameterized_clusters_assign_slot_hart_ids(self):
        for count in (1, 7):
            tiles = [COHERENT_TILE for slot in range(count)]
            selected = self.selected(self.manifest(tiles, name=f'count{count}'), name=f'count{count}-build')
            self.assertEqual(selected.config['num_tiles'], count)
            self.assertEqual([record['hart_id'] for record in selected.tile_records], list(range(count)))
            self.assertIn(f".HART_ID(32'd{count - 1})", (selected.generated / 'tile_cluster.sv').read_text())
            if shutil.which('verilator'):
                result = subprocess.run(['verilator', '--lint-only', '--timing', '-Wno-fatal',
                    *selected.verilator_flags(), '--top-module', 'cpu_synthesis_top',
                    *map(str, selected.synthesis_sources('cpu'))], capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_cache_capabilities_come_from_cache(self):
        from scripts.build.components import Components
        original = Components.load
        def load(components, path, active=()):
            record = original(components, path, active)
            if Path(path).resolve() == fixture_tile('scalar', 'data_cache'):
                record = deepcopy(record)
                # Per-slot metadata uses the selected cache capability record.
                record['capabilities']['coherence'] = 'partial'
            return record
        with patch.object(Components, 'load', load):
            selected = self.selected()
        self.assertEqual([record['coherence'] for record in selected.tile_records],
                         ['partial', 'partial'])

    def test_boot_service_accepts_shared_vector_tile_arrays(self):
        from scripts.build.software import boot_service
        selected = self.selected(self.manifest([COHERENT_TILE, COHERENT_TILE], name='pair'), name='pair-build')
        service = manifests.load(selected.boot_service, manifests.SERVICE)
        self.assertEqual(boot_service(selected)['transport'], service['transport'])
        self.assertEqual(selected.software_target['hart_count'], 2)
        self.assertIn('HART_COUNT = NUM_HARTS;', (selected.generated / 'memory.ld').read_text())
        self.assertIn('PRISM_HART_COUNT 0x00000002', (selected.generated / 'prism_memory_map.h').read_text())
        cluster = (selected.generated / 'tile_cluster.sv').read_text()
        self.assertIn('input logic [NUM_HARTS-1:0] soft_irq', cluster)
        for hart in range(2):
            self.assertIn(f'.soft_irq(soft_irq[{hart}])', cluster)
        bank = (selected.generated / 'soc_peripherals.sv').read_text()
        self.assertIn('.NUM_HARTS(NUM_HARTS)', bank)
        self.assertIn('.software_irq(machine_software_irq)', bank)
        single = self.selected(self.manifest([COHERENT_TILE], name='single'), name='single-build')
        self.assertEqual(boot_service(single, single.boot_service)['transport'], service['transport'])

    @unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
    def test_system_metadata_carries_tile_records(self):
        from scripts.build.system import Clock, SoC, System, SystemLayout
        anchor = f'boot_service = {json.dumps(str(ROOT / "boot/service.toml"))}'
        self.assertEqual(self.text.count(anchor), 1)
        manifest = self.manifest(text=self.text.replace(anchor, 'boot_service = false'))
        spec = System((SoC('cluster', str(manifest), 'cpu', 'cpu'),), (Clock('cpu'),))
        selected = SystemLayout(spec, output=self.root / 'system')
        record = json.loads((selected.generated / 'manifest.json').read_text())['socs'][0]
        expected = str(fixture_tile('coherent_pair', 'data_cache'))
        self.assertEqual([record['data_cache'] for record in record['tiles']], [expected, expected])

    @unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
    def test_system_tracks_sources_only_in_a_later_tile_entry_point(self):
        from scripts import workflow
        from scripts.build.system import Clock, SoC, System, SystemLayout
        parent = fixture_tile('coherent_pair', 'core')
        files = Components().load(parent)['entrypoints']['tile']['files']
        extra = self.root / 'slot_only.sv'
        extra.write_text('module slot_only; endmodule\n')
        sources = [str((parent.parent / file).resolve()) for file in files] + [str(extra)]
        core = self.root / 'core.toml'
        core.write_text(f'extends = {json.dumps(str(parent))}\n[entrypoints.tile]\nfiles = {json.dumps(sources)}\n')
        tile = self.root / 'tile.toml'
        tile.write_text('name = "variant"\ncore = "core.toml"\n' +
                        ''.join(f'{key} = {json.dumps(str(fixture_tile("coherent_pair", key)))}\n'
                                for key in ('instruction_cache', 'data_cache')))
        anchor = f'boot_service = {json.dumps(str(ROOT / "boot/service.toml"))}'
        self.assertEqual(self.text.count(anchor), 1)
        manifest = self.manifest([COHERENT_TILE, tile], text=self.text.replace(anchor, 'boot_service = false'))
        spec = System((SoC('cluster', str(manifest), 'cpu', 'cpu'),), (Clock('cpu'),))
        selected = SystemLayout(spec, output=self.root / 'system')
        board = self.root / 'board.json'
        board.write_text('{"inputs": {}}')
        self.assertIn(str(extra), workflow.descriptor_inputs([], selected, {'manifest': board}))

    def test_workflow_record_and_layout_json_carry_tile_records(self):
        from scripts import workflow
        from scripts.build import layout
        selected = self.selected()
        with patch.object(layout, 'Layout', return_value=selected), patch('scripts.build.lint.lint'):
            self.assertEqual(workflow.main(['lint', str(selected.config_path)]), 0)
        record = json.loads((selected.build_root / 'lint/run.json').read_text())
        self.assertEqual(record['tiles'], selected.tile_records)
        output = io.StringIO()
        with patch.object(layout, 'Layout', return_value=selected), \
                patch('sys.argv', ['layout.py']), contextlib.redirect_stdout(output):
            layout.main()
        self.assertEqual(json.loads(output.getvalue())['tiles'], selected.tile_records)

    def test_bitstream_inputs_list_the_sources_of_every_slot(self):
        from scripts import workflow
        require_socs(fixture_path('mixed_cores'))
        selected = self.selected(fixture_path('mixed_cores'))
        cores = [set(map(str, tile.core_inputs)) for tile in selected.tiles]
        self.assertTrue(cores[1] - cores[0], 'the fixture gives its slots different cores')
        record = self.root / 'manifest.json'
        record.write_text('{"inputs": {}, "socs": [], "uart_bridges": {}}')
        system = SimpleNamespace(sources=[], layouts={'cluster': selected}, generated=self.root, boot_services={})
        inputs = set(workflow.descriptor_inputs([], system, {'manifest': record}))
        for slot, sources in enumerate(cores):
            with self.subTest(slot=slot):
                self.assertLessEqual(sources, inputs)

    def test_one_tile_cluster_omits_the_multi_hart_define(self):
        selected = self.selected(fixture_path('extended_devices'), name='one_tile')
        header = (selected.generated / 'tile_selection.vh').read_text()
        self.assertIn('`define PRISM_TILE_ARRAY', header)
        self.assertIn('`define PRISM_NUM_HARTS 1', header)
        self.assertNotIn('PRISM_MULTI_HART', header)

    def test_single_tile_runners_reject_a_cluster(self):
        from scripts import workflow
        from scripts.build import layout
        clusters = ((self.selected(), 2), (self.selected(fixture_path('extended_devices'), name='one_tile'), 1))
        for selected, count in clusters:
            fabric = (selected.config_root / selected.config['fabric']).resolve()
            for scope in ('core', 'tile'):
                arguments = ['gls', str(selected.config_path), f'PLATFORM={fixture_board()}', f'BOUNDARY={scope}']
                with self.subTest(scope=scope, tiles=count), patch.object(layout, 'Layout', return_value=selected), \
                        patch.object(workflow.Action, 'run') as run:
                    output = io.StringIO()
                    with contextlib.redirect_stderr(output):
                        self.assertEqual(workflow.main(arguments), 1)
                    message = ' '.join(output.getvalue().split())
                    self.assertIn('BOUNDARY=core or tile needs one tile on a fabric without integration.tile_array; '
                                  f'fabric {fabric} declares it, so this {count}-tile SoC is a tile array', message)
                    self.assertIn('Set fabric in your SoC manifest', message)
                    run.assert_not_called()

    def test_gls_soc_scope_accepts_a_cluster(self):
        from scripts import gate_level, workflow
        from scripts.build import layout
        clusters = ((self.selected(), 2), (self.selected(fixture_path('extended_devices'), name='one_tile'), 1))
        for selected, count in clusters:
            for extra in ([], ['BOUNDARY=soc']):
                arguments = ['gls', str(selected.config_path), f'PLATFORM={fixture_board()}', *extra]
                with self.subTest(extra=extra, tiles=count), patch.object(layout, 'Layout', return_value=selected), \
                        patch.object(gate_level, 'run', return_value=[{'scope': 'soc', 'status': 'passed'}]) as run:
                    self.assertEqual(workflow.main(arguments), 0)
                    run.assert_called_once()
                    self.assertEqual(run.call_args.args[1], 'soc' if extra else None)
                    record = json.loads((selected.build_root / 'gls/run.json').read_text())
                    self.assertEqual(record['tiles'], selected.tile_records)

        # Explicit assembly PROGRAM on a cluster skips the scalar-only view and fails.
        selected = self.selected()
        assembly = gate_level.DEFAULT_PROGRAMS['tile']
        arguments = ['gls', str(selected.config_path), f'PLATFORM={fixture_board()}', f'PROGRAM={assembly}']
        with patch.object(layout, 'Layout', return_value=selected):
            output = io.StringIO()
            with contextlib.redirect_stderr(output):
                self.assertEqual(workflow.main(arguments), 1)
            self.assertIn('Gate-level selection skipped every requested case', output.getvalue())
            self.assertIn('requires a scalar SoC', output.getvalue())

    def test_benchmark_accepts_a_cluster(self):
        from scripts import workflow
        from scripts.build import layout
        clusters = ((self.selected(), 2), (self.selected(fixture_path('extended_devices'), name='one_tile'), 1))
        for selected, count in clusters:
            with self.subTest(tiles=count), patch.object(layout, 'Layout', return_value=selected), \
                    patch.object(workflow.Action, 'run') as run:
                self.assertEqual(workflow.main(['benchmark', str(selected.config_path)]), 0)
                run.assert_called_once()
                self.assertEqual(run.call_args.kwargs['config'], selected.config_path)
                record = json.loads((selected.build_root / 'benchmark/run.json').read_text())
                self.assertEqual(record['tiles'], selected.tile_records)

    def test_module_isolation_preserves_shared_members_ports_and_name_prefixes(self):
        text = '''package shared; typedef struct packed {logic control; logic alu;} packet; endpackage
interface control_if; shared::packet control; endinterface
module control #(parameter bit ENABLE=1)(control_if cif);
assign cif.control.alu = ENABLE;
endmodule : control
module control_extra; endmodule
module tile;
control_if control_port();
control #(.ENABLE(1)) control_inst(.cif(control_port));
control_extra control_extra_inst();
endmodule
'''
        result, names = module_sources(text, 'slot_')
        self.assertNotIn('package shared', result)
        self.assertNotIn('interface control_if;', result)
        self.assertIn('cif.control.alu', result)
        self.assertIn('control_if control_port()', result)
        self.assertIn('slot_control #(.ENABLE(1)) control_inst', result)
        self.assertIn('slot_control_extra control_extra_inst', result)
        self.assertIn('endmodule : slot_control', result)
        self.assertEqual(names['control_extra'], 'slot_control_extra')
        shared = {}
        module_sources(text, 'first_', shared)
        anchor = 'logic alu;'
        self.assertEqual(text.count(anchor), 1)
        # The unchanged interface names the changed package, so both take the prefix.
        changed = text.replace(anchor, 'logic [1:0] alu;')
        private, _ = module_sources(changed, 'second_', shared)
        self.assertIn('package second_shared;', private)
        self.assertIn('interface second_control_if; second_shared::packet control;', private)
        self.assertIn('second_control_if control_port()', private)
        with self.assertRaisesRegex(ValueError, 'interface control_if uses shared, which differs'):
            module_sources(changed, 'second_', shared, ('control_if',))
        interface = 'shared::packet control;'
        self.assertEqual(text.count(interface), 1)
        private, _ = module_sources(text.replace(interface, 'logic control;'), 'third_', shared)
        self.assertIn('interface third_control_if;', private)
        self.assertIn('module third_control #(parameter bit ENABLE=1)(third_control_if cif);', private)
        self.assertIn('third_control_if control_port()', private)
        self.assertIn('cif.control.alu', private)
        with self.assertRaisesRegex(ValueError, 'identical shared interface control_if'):
            module_sources(text.replace(interface, 'logic control;'), 'fourth_', shared, ('control_if',))

    def test_module_prefix_respects_dollar_signs_in_names(self):
        text = """module leaf; endmodule : leaf
module leaf$child; leaf child(); endmodule : leaf$child
module tail$; leaf$child nested(); endmodule : tail$
module parent; tail$ last(); endmodule
"""
        result, _ = module_sources(text, 'slot_')
        self.assertEqual(result, """module slot_leaf; endmodule : slot_leaf
module slot_leaf$child; slot_leaf child(); endmodule : slot_leaf$child
module slot_tail$; slot_leaf$child nested(); endmodule : slot_tail$
module slot_parent; slot_tail$ last(); endmodule
""")

    def test_explicit_lifetimes_preserve_names_and_private_package_references(self):
        for lifetime in ('automatic', 'static'):
            with self.subTest(lifetime=lifetime):
                text = f'package {lifetime} settings;\n    localparam int DEPTH = 4;\nendpackage : settings\n'
                text += f'interface {lifetime} link;\n    logic valid;\nendinterface : link\n'
                text += f'module {lifetime} leaf;\n    localparam int D = settings::DEPTH;\nendmodule : leaf\n'
                text += f'module {lifetime} core_tile;\n    leaf child();\nendmodule : core_tile\n'
                shared = {}
                first, mapping = module_sources(text, 'first_', shared)
                self.assertEqual(mapping, {'leaf': 'first_leaf', 'core_tile': 'first_core_tile'})
                self.assertIn(f'module {lifetime} first_core_tile', first)
                self.assertIn('first_leaf child()', first)
                self.assertIn('endmodule : first_core_tile', first)
                self.assertNotIn(f'interface {lifetime} link', first)
                anchor = 'DEPTH = 4'
                self.assertEqual(text.count(anchor), 1)
                second, _ = module_sources(text.replace(anchor, 'DEPTH = 8'), 'second_', shared)
                self.assertIn(f'package {lifetime} second_settings', second)
                self.assertIn('second_settings::DEPTH', second)
                self.assertIn('endpackage : second_settings', second)

    def test_a_differing_private_package_takes_the_slot_prefix(self):
        text = '''package private_pkg; localparam int DEPTH = 4; endpackage : private_pkg
module user; localparam int D = private_pkg::DEPTH; endmodule
'''
        shared = {}
        first, _ = module_sources(text, 'first_', shared)
        self.assertNotIn('package private_pkg', first)
        anchor = 'DEPTH = 4'
        self.assertEqual(text.count(anchor), 1)
        second, mapping = module_sources(text.replace(anchor, 'DEPTH = 0'), 'second_', shared)
        self.assertEqual(mapping['private_pkg'], 'second_private_pkg')
        self.assertIn('package second_private_pkg; localparam int DEPTH = 0; endpackage : second_private_pkg', second)
        self.assertIn('second_private_pkg::DEPTH', second)
        same, _ = module_sources(text, 'third_', shared)
        self.assertNotIn('private_pkg;', same)

    @unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
    def test_dual_real_tiles_and_bus_are_elaborated_in_one_soc(self):
        selected = self.selected()
        xml = self.root / 'soc.xml'
        result = subprocess.run(['verilator', '--xml-only', '--xml-output', str(xml), '--timing', '-Wno-fatal',
            *selected.verilator_flags(), '--top-module', selected.synthesis_top('soc'),
            *map(str, selected.synthesis_sources('soc'))], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        names = {m.get('origName') for m in ET.parse(xml).findall('./netlist/module')}
        for slot, tile in enumerate(selected.tiles):
            _, entry, cache = tile.cache_components['data']
            tops = (tile.core['entrypoints']['tile']['top'], cache['entrypoints'][entry]['top'])
            for top in tops:
                self.assertIn(f'prism_slot{slot}_{top}', names)
        self.assertIn(selected.fabric['entrypoints']['fabric']['top'], names)

    def test_coherent_fabric_rejects_a_noncoherent_cache_with_slot_and_path(self):
        live = self.root / 'live.toml'
        core = fixture_tile('coherent_pair', 'core')
        live.write_text('name = "live"\n'
                            f'core = {json.dumps(str(core))}\n'
                            f'instruction_cache = "{transport_for(core, "instruction")}"\n'
                            f'data_cache = "{fixture_path("noncoherent_data_cache", section="components")}"\n')
        for tile in (live,):
            path = self.manifest([COHERENT_TILE, tile])
            with self.assertRaisesRegex(ValueError, r'Slot 1: data cache .*interfaces.coherent'):
                self.selected(path)

    def test_cached_and_uncached_tiles_join_coherent_arrays(self):
        cache = Components().load(fixture_tile('coherent_pair', 'data_cache'))
        protocol = cache['microarchitecture'].get('COHERENCE_PROTOCOL',
            cache['microarchitecture_options']['COHERENCE_PROTOCOL'].get('default'))
        core = 'cacheless'
        core_path = fixture_tile(core, 'core')
        bypass = self.root / f'{core}-uncached.toml'
        bypass.write_text(f'name = "{core}_uncached"\n'
                            f'core = "{core_path}"\n'
                            f'instruction_cache = "{transport_for(core_path, "instruction")}"\n'
                            f'data_cache = "{transport_for(core_path, "data")}"\n')
        cached = self.root / f'{core}-cached.toml'
        cached_data = fixture_tile("scalar", "data_cache")
        cached.write_text(f'name = "{core}_cached"\n'
                          f'core = "{core_path}"\n'
                          f'instruction_cache = "{fixture_tile("scalar", "instruction_cache")}"\n'
                          f'data_cache = "{cached_data}"\n')
        # The cached tile's data cache declares a probe define that the transport lacks.
        # The core declares the same name and a core-only define in every slot.
        probe = '`define PRISM_TEST_CACHE_PROBE\n'
        core_define = '`define PRISM_TEST_CORE_PROBE\n'
        original = Components.load

        def load(components, path, active=()):
            data = original(components, path, active)
            if Path(path).resolve() == cached_data:
                data = deepcopy(data)
                data['entrypoints']['data_cache']['integration'] = {'defines': ['PRISM_TEST_CACHE_PROBE']}
            elif Path(path).resolve() == core_path:
                data = deepcopy(data)
                integration = data.setdefault('integration', {})
                integration['defines'] = [*integration.get('defines', []), 'PRISM_TEST_CACHE_PROBE', 'PRISM_TEST_CORE_PROBE']
            return data

        paths = [cached, bypass]
        with self.subTest(core=core, paths=paths), patch.object(Components, 'load', load):
            selected = self.selected(self.manifest(paths))
            for index, path in enumerate(paths):
                record = selected.tile_records[index]
                self.assertEqual(record['coherent_interface'], 'prism_coherent_bus_v1')
                self.assertEqual(record['coherence_protocol'], None if path == bypass else protocol)
                if path == bypass:
                    self.assertFalse(record['cache_capabilities']['allocates_lines'])
                    self.assertTrue(selected.tiles[index].core['cacheless'])
            # Slot 0 defines both cache macros and its probe; slot 1 allocates no lines,
            # and its header has the probe only from the core.
            self.assertIn(probe, (selected.tiles[1].generated / 'tile_selection.vh').read_text())
            for define in ('`define PRISM_HAS_ICACHE\n', '`define PRISM_HAS_DCACHE\n', probe):
                self.assertIn(define, (selected.tiles[0].generated / 'tile_selection.vh').read_text())
                self.assertNotIn(define, (selected.generated / 'tile_selection.vh').read_text())
            self.assertIn(core_define, (selected.generated / 'tile_selection.vh').read_text())
            uniform = self.selected(self.manifest([cached, cached], name='uniform'), name='uniform')
            for define in ('`define PRISM_HAS_DCACHE\n', probe, core_define):
                self.assertIn(define, (uniform.generated / 'tile_selection.vh').read_text())

    def test_cluster_rejects_atomics_without_shared_memory_atomicity(self):
        from scripts.build.components import Components
        original = Components.load
        scalar_core = fixture_tile('cacheless', 'core')
        def load(components, path, active=()):
            record = original(components, path, active)
            if Path(path).resolve() == scalar_core:
                record = deepcopy(record)
                record['isa'] = 'rv32ia_zicsr_zifencei'
                record['capabilities']['shared_memory_atomics'] = False
            return record
        tile = self.root / 'atomic_probe.toml'
        tile.write_text(f'name = "atomic_probe"\ncore = {json.dumps(str(scalar_core))}\n'
                        f'instruction_cache = "{transport_for(scalar_core, "instruction")}"\n'
                        f'data_cache = "{transport_for(scalar_core, "data")}"\n')
        with patch.object(Components, 'load', load):
            with self.assertRaisesRegex(ValueError, 'atomic only within one hart'):
                self.selected(self.manifest([tile, tile], name='atomic-pair'), name='atomic-pair-build')
            self.selected(self.manifest([tile], name='atomic-single'), name='atomic-single-build')


if __name__ == '__main__':
    unittest.main()
