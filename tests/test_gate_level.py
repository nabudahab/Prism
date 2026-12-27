"""Check gate-level trace and scope contracts, model reuse, reset timing and SDF pulses.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_gate_level
Reset trials use Verilator, and pulse trials use Vivado's simulator.
`make gls` exercises netlist comparisons; test_workflow covers command dispatch.
"""
from contextlib import redirect_stdout
import gzip
import io
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import tomllib
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from scripts import gate_level
from scripts.build import implementation, layout as layout_module
from scripts.build.memory_primitives import Architecture, Undeclared
from scripts.build.soc import gls_peripheral_outputs
from tests.soc_inputs import copy_configs, fixture_input, fixture_path, fixture_tile, soc_text
from tests.source_gate import require_socs
from scripts.build.layout import Layout


def write_trace(directory, name, lines):
    path = Path(directory) / name
    path.write_text("".join(f"{cycle} {value}\n" for cycle, value in lines))
    return path


class TraceComparisonTests(unittest.TestCase):
    """Exercise trace shape validation, unknown values and final RAM comparison."""

    def test_empty_or_missing_initial_trace_cannot_pass(self):
        with tempfile.TemporaryDirectory() as directory:
            for lines in ([], [(2, '00')]):
                with self.subTest(lines=lines):
                    rtl = write_trace(directory, 'rtl', lines)
                    netlist = write_trace(directory, 'netlist', lines)
                    with self.assertRaisesRegex(ValueError, 'initial sample'):
                        gate_level.compare_traces(rtl, netlist, 10)

    def test_trace_cycles_and_width_must_be_consistent(self):
        with tempfile.TemporaryDirectory() as directory:
            rtl = write_trace(directory, 'rtl', [(1, '00')])
            for lines in ([(1, '00'), (1, '01')], [(1, '00'), (0, '01')],
                          [(1, '00'), (2, '1')], [(1, 'zz'), (2, 'gg')]):
                with self.subTest(lines=lines):
                    invalid = write_trace(directory, 'invalid', lines)
                    with self.assertRaisesRegex(ValueError, 'trace'):
                        gate_level.compare_traces(rtl, invalid, 10)

    def test_constant_trace_covers_the_entire_window(self):
        with tempfile.TemporaryDirectory() as directory:
            rtl = write_trace(directory, 'rtl', [(1, '00')])
            netlist = write_trace(directory, 'netlist', [(1, '00')])
            self.assertEqual(gate_level.compare_traces(rtl, netlist, 100), [])

    def test_known_initial_peripheral_value_must_match(self):
        with tempfile.TemporaryDirectory() as directory:
            for later in ([], [(5, 'a2'), (8, 'a3')]):
                with self.subTest(later=later):
                    rtl = write_trace(directory, 'rtl', [(1, 'a0'), *later])
                    netlist = write_trace(directory, 'netlist', [(1, 'a1'), *later])
                    self.assertTrue(gate_level.compare_traces(rtl, netlist, 10, 1))

    def test_unknown_initial_peripheral_nibble_is_masked(self):
        with tempfile.TemporaryDirectory() as directory:
            rtl = write_trace(directory, 'rtl', [(1, 'ax')])
            netlist = write_trace(directory, 'netlist', [(1, 'a1')])
            self.assertEqual(gate_level.compare_traces(rtl, netlist, 10, 1), [])

    def test_empty_truncated_or_malformed_memory_cannot_pass(self):
        with tempfile.TemporaryDirectory() as directory:
            rtl = Path(directory) / 'rtl'
            netlist = Path(directory) / 'netlist'
            for contents in ('', '// header only\n', '00000001\n', '00000001\njunk\n'):
                with self.subTest(contents=contents):
                    rtl.write_text(contents)
                    netlist.write_text(contents)
                    self.assertTrue(gate_level.compare_images(rtl, netlist, 2))
            rtl.write_text('00000001\n00000002\n')
            netlist.write_text(rtl.read_text())
            self.assertEqual(gate_level.compare_images(rtl, netlist, 2), [])

    def test_identical_change_lists_match(self):
        with tempfile.TemporaryDirectory() as directory:
            rtl = write_trace(directory, "rtl", [(1, "0a"), (5, "1b")])
            netlist = write_trace(directory, "netlist", [(1, "0a"), (5, "1b")])
            self.assertEqual(gate_level.compare_traces(rtl, netlist, 10), [])

    def test_late_change_is_reported_at_its_cycle(self):
        with tempfile.TemporaryDirectory() as directory:
            rtl = write_trace(directory, "rtl", [(1, "0a"), (5, "1b")])
            netlist = write_trace(directory, "netlist", [(1, "0a"), (6, "1b")])
            errors = gate_level.compare_traces(rtl, netlist, 10)
            self.assertTrue(errors[0].startswith("cycle 5:"))

    def test_unknown_rtl_nibble_is_a_dont_care(self):
        with tempfile.TemporaryDirectory() as directory:
            rtl = write_trace(directory, "rtl", [(1, "x0")])
            netlist = write_trace(directory, "netlist", [(1, "30")])
            self.assertEqual(gate_level.compare_traces(rtl, netlist, 4), [])

    def test_unknown_netlist_nibble_is_a_mismatch(self):
        with tempfile.TemporaryDirectory() as directory:
            rtl = write_trace(directory, "rtl", [(1, "30")])
            netlist = write_trace(directory, "netlist", [(1, "X0")])
            self.assertEqual(len(gate_level.compare_traces(rtl, netlist, 4)), 1)

    def test_changes_after_the_window_are_ignored(self):
        with tempfile.TemporaryDirectory() as directory:
            rtl = write_trace(directory, "rtl", [(1, "00"), (9, "01")])
            netlist = write_trace(directory, "netlist", [(1, "00"), (9, "02")])
            self.assertEqual(gate_level.compare_traces(rtl, netlist, 8), [])

    def test_peripheral_digits_allow_bounded_skew(self):
        with tempfile.TemporaryDirectory() as directory:
            rtl = write_trace(directory, "rtl", [(1, "a9"), (10, "a1"), (18, "a9")])
            netlist = write_trace(directory, "netlist", [(1, "a9"), (11, "a1"), (19, "a9")])
            self.assertEqual(gate_level.compare_traces(rtl, netlist, 30, 1), [])
            self.assertTrue(gate_level.compare_traces(rtl, netlist, 30, 0))

    def test_peripheral_digits_still_need_the_same_values(self):
        with tempfile.TemporaryDirectory() as directory:
            rtl = write_trace(directory, "rtl", [(1, "a9"), (10, "a1")])
            wrong = write_trace(directory, "wrong", [(1, "a9"), (10, "a8")])
            self.assertTrue(gate_level.compare_traces(rtl, wrong, 30, 1))

    def test_peripheral_waveform_may_shift_but_keeps_its_spacing(self):
        with tempfile.TemporaryDirectory() as directory:
            rtl = write_trace(directory, "rtl", [(1, "a9"), (10, "a1"), (18, "a9"), (26, "a1")])
            shifted = write_trace(directory, "shifted", [(1, "a9"), (24, "a1"), (32, "a9"), (40, "a1")])
            stretched = write_trace(directory, "stretched",
                                    [(1, "a9"), (10, "a1"), (18 + gate_level.PERIPHERAL_SKEW + 1, "a9"), (40, "a1")])
            self.assertEqual(gate_level.compare_traces(rtl, shifted, 60, 1), [])
            self.assertTrue(gate_level.compare_traces(rtl, stretched, 60, 1))

    def test_memory_images_compare_by_word(self):
        with tempfile.TemporaryDirectory() as directory:
            rtl = write_trace(directory, "a", [])
            rtl.write_text("// header\n00000001\n00000002\n")
            netlist = Path(directory) / "b"
            netlist.write_text("00000001\n00000003\n")
            self.assertEqual(gate_level.compare_images(rtl, netlist), ["word 0x0001: RTL 00000002 netlist 00000003"])

    def test_timing_check_messages_are_recognized(self):
        self.assertTrue(gate_level.TIMING_CHECK.search("WARNING: Timing violation in scope /tb/dut/x"))
        self.assertTrue(gate_level.TIMING_CHECK.search("$setuphold( posedge clk:10 ns, D:9.9 ns, 0.1 : 100 ps)"))
        self.assertFalse(gate_level.TIMING_CHECK.search("GATE_LEVEL_WINDOW cycles=10"))

    def test_timing_view_requires_a_successful_sdf_annotation(self):
        class XsimLayout:
            def xsim_flags(self):
                return []

        annotated = 'INFO: [XSIM 43-3452] SDF backannotation was successful for SDF file "n.sdf"\n'
        with tempfile.TemporaryDirectory() as directory:
            directory = Path(directory)
            cache = directory / "cache"
            cache.mkdir()
            (cache / "netlist.v").write_text('module top; endmodule\n')
            (cache / "netlist.sdf").write_text("SDF\n")
            plan = {"support": [], "bench": directory / "bench.sv", "netlist": cache / "netlist.v", "top": "top"}
            with patch.object(gate_level, "glbl_source", return_value=directory / "glbl.v"):
                # The second run_logged call is the elaboration.
                with patch.object(gate_level, "run_logged", side_effect=[(0, ""), (0, "")]):
                    with self.assertRaisesRegex(RuntimeError, "SDF annotation did not succeed"):
                        gate_level.compile_view(XsimLayout(), plan, "timing", directory, "netlist")
                with patch.object(gate_level, "run_logged", side_effect=[(0, ""), (0, annotated)]):
                    gate_level.compile_view(XsimLayout(), plan, "timing", directory, "netlist")
                with patch.object(gate_level, "run_logged", side_effect=[(0, ""), (0, "")]):
                    gate_level.compile_view(XsimLayout(), plan, "routed", directory, "netlist")


class ScopeTests(unittest.TestCase):
    """Check the bench and source boundaries selected for each gate-level scope."""

    def setUp(self):
        self.layout = Layout(fixture_path('scalar'))

    def test_scopes_use_simulation_wrappers(self):
        for scope in ("soc", "tile"):
            plan = gate_level.scope_plan(self.layout, scope)
            self.assertEqual(plan["wrapper"], self.layout.synthesis_top(scope))
            self.assertEqual(plan["profile"], "registered")
            self.assertTrue(plan["bench"].is_file())
            self.assertEqual(plan["top"], plan["wrapper"] + "_tb")
            self.assertEqual(plan["bench"].stem, plan["top"])

    def test_core_bench_uses_the_declared_top_and_boundary(self):
        plan = gate_level.scope_plan(self.layout, "core")
        declared = self.layout.core['entrypoints']['core_gate_level']
        self.assertEqual(plan["top"], declared['top'])
        self.assertEqual(plan["profile"], declared.get('boundary', 'registered'))
        self.assertEqual(gate_level.available_scopes(self.layout), ["soc", "tile", "core"])

    def test_core_scope_without_bench_is_rejected(self):
        del self.layout.core["entrypoints"]["core_gate_level"]
        with self.assertRaisesRegex(ValueError, "core_gate_level"):
            gate_level.scope_plan(self.layout, "core")
        self.assertEqual(gate_level.available_scopes(self.layout), ["soc", "tile"])

    def test_program_kind_matches_scope(self):
        gate_level.program_kind("soc", Path("app.c"))
        gate_level.program_kind("tile", Path("flat.S"))
        with self.assertRaisesRegex(ValueError, "RAM-linked C"):
            gate_level.program_kind("soc", Path("flat.S"))
        with self.assertRaisesRegex(ValueError, "RAM-linked"):
            gate_level.program_kind("core", Path("app.c"))


class SelectionTests(unittest.TestCase):
    """Check gate-level workload selection before any netlist comparison."""

    def setUp(self):
        self.layout = Layout(fixture_path('scalar'))

    def program_bench(self, scope):
        from scripts.build.objects import simulation_bench
        descriptions = [simulation_bench(name, self.layout) for name in self.layout.core['unit_tests']]
        return next(bench for bench in descriptions if bench.runner.get('gls_scope') == scope)

    def latency_case(self, bench):
        return next(case for case in gate_level.bench_cases.available(bench, self.layout)
                    if 'memory_latency' in case and 'max_cycles' in case)

    def test_timing_rejects_same_cycle_boundaries_before_any_comparison(self):
        entry = self.layout.core['entrypoints']['core_gate_level']
        entry['boundary'] = 'same_cycle'
        description = self.program_bench('core')
        case = self.latency_case(description)
        source = case['programs'][0]['source']
        selections = (
            ("core", {}, "BOUNDARY=core"),
            (None, {"bench": description.source, "case_name": case['name']}, description.top),
            (None, {"bench": description.source, "program": source}, description.top),
            (None, {}, description.top),
        )
        with tempfile.TemporaryDirectory() as directory, patch.object(gate_level, "run_scope") as run:
            for scope, options, label in selections:
                with self.subTest(scope=scope, **options):
                    with self.assertRaisesRegex(ValueError, f"{label} has no continuous timing netlist.*NETLIST=routed"):
                        gate_level.run(self.layout, scope, directory, mode="timing", cpu_mhz=100, part="test", **options)
            run.assert_not_called()

    def test_core_and_tile_comparisons_use_the_requested_compatible_mode(self):
        selections = (("core", "routed"), ("core", "functional"), ("tile", "timing"))
        with tempfile.TemporaryDirectory() as directory, patch.object(gate_level, "run_scope") as run:
            for scope, mode in selections:
                description = self.program_bench(scope)
                case = self.latency_case(description)
                with self.subTest(scope=scope, mode=mode):
                    run.return_value = {"scope": scope, "status": "passed"}
                    gate_level.run(self.layout, None, directory, bench=description.source, case_name=case['name'],
                                   mode=mode, cpu_mhz=100, part="test")
                    self.assertEqual((run.call_args.args[1], run.call_args.args[2].mode), (scope, mode))

    def test_suite_uses_simulation_cases_and_explains_unsupported_records(self):
        from scripts.build.component_tests import soc_targets

        records = list(gate_level.selected_cases(self.layout, None, None, None))
        expected = [(target.name, name) for target in soc_targets(self.layout)
                    for name in target.cases or (None,)]
        self.assertEqual([(name, case["name"] if case else None) for name, _, case in records], expected)
        unsupported, _, case = next(record for record in records if record[1] is None and record[2] is not None)
        with tempfile.TemporaryDirectory() as directory, redirect_stdout(io.StringIO()) as stdout:
            reports = gate_level.run(self.layout, None, directory, bench=unsupported, case_name=case['name'],
                                     mode="functional", cpu_mhz=100, part="test")
        self.assertEqual(reports[0]["status"], "skipped")
        self.assertIn(f"SKIP {unsupported} CASE={case['name']}: the bench has no netlist view", stdout.getvalue())

    def test_new_core_declares_assembly_default_latency_and_gls_scope(self):
        from scripts.build.component_tests import tile_component_layout
        from scripts.build.components import Components
        from tests.component_inputs import ComponentFixture

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            fixture = ComponentFixture(root / 'fixture')
            component = fixture.component
            core = component / 'core.toml'
            core.write_text('test_tile = "tile.toml"\ntest_dirs = ["."]\nunit_tests = ["execute_fixture_tb"]\n'
                            + core.read_text())
            source = component / 'execute_fixture_tb.sv'
            source.write_text('module execute_fixture_tb; endmodule\n')
            workload = component / 'fixture.S'
            workload.write_text('wfi\n')
            source.with_suffix('.toml').write_text(
                'source = "execute_fixture_tb.sv"\n'
                '[runner]\nprogram = "assembly"\ndefault_assembly = true\n'
                'accepts_latency = true\ngls_scope = "tile"\n'
                '[[cases]]\nname = "workload"\nmemory_latency = 11\nmax_cycles = 1234\n'
                '[[cases.programs]]\nname = "app"\nsource = "fixture.S"\n')
            fixture_soc = root / 'fixture_soc.toml'
            fixture_soc.write_text(f'extends = "{self.layout.root / "testbench/soc/component_test.toml"}"\n'
                                   'target_clock_mhz = 83\n')
            core.write_text(f'test_soc = "{fixture_soc}"\n' + core.read_text())
            layout, skipped = tile_component_layout(core, Components().load(core), root / 'context')
            self.assertEqual(layout.config['target_clock_mhz'], 83)
            self.assertEqual(skipped, [])
            name, description, case = next(gate_level.selected_cases(layout, None, None, workload))
            self.assertEqual(name, source.stem)
            self.assertTrue(case['programs'][0]['reference'])
            self.assertEqual(case['programs'][0]['source'], workload)
            self.assertIsNone(gate_level.skip_reason(layout, name, description, case))
            with patch.object(gate_level, "run_scope", return_value={"status": "passed", "scope": "tile"}) as run:
                gate_level.run(layout, None, root / 'reports', bench=source, case_name='workload',
                               mode='functional', cpu_mhz=100, part='fixture')
            self.assertEqual(run.call_args.args[1], 'tile')
            self.assertEqual((run.call_args.args[2].latency, run.call_args.args[2].max_cycles), (11, 1234))

    def test_soc_program_runs_the_same_case_top_and_image_in_every_view(self):
        source = gate_level.DEFAULT_PROGRAMS["soc"]
        with tempfile.TemporaryDirectory() as directory, \
                patch.object(gate_level.bench_cases, 'prepare', return_value=({}, [], source)) as prepare, \
                patch.object(gate_level, 'implement', return_value={"netlist": str(source)}) as implement, \
                patch.object(gate_level, 'simulate', return_value={"halt_cycle": 3}) as simulate, \
                patch.object(gate_level, 'compare_traces', return_value=[]), \
                patch.object(gate_level, 'compare_images', return_value=[]) as compare:
            reports = gate_level.run(self.layout, None, directory, program=source,
                                     mode="functional", cpu_mhz=100, part="test")
        self.assertEqual(reports[0]["status"], "passed")
        prepare.assert_called_once()
        self.assertEqual(prepare.call_args.args[1]["programs"][0]["source"], source)
        self.assertEqual(len(implement.call_args.args), 5)
        self.assertEqual([(call.args[1]["top"], call.kwargs["view"], call.kwargs["image"])
                          for call in simulate.call_args_list],
                         [("system_tb", view, source) for view in ("reference", "rtl", "netlist")])
        self.assertEqual(compare.call_args.args[2], self.layout.memory["ram_bytes"] // 4)

    @unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
    def test_tile_array_runs_soc_scope_and_skips_scalar_only_scopes(self):
        source = gate_level.DEFAULT_PROGRAMS["soc"]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            array = Layout(fixture_path('coherent_pair'), build_root=root / 'layout')
            self.assertEqual(gate_level.available_scopes(array), ["soc"])
            self.assertEqual(gate_level.scope_plan(array, "soc")["wrapper"], array.synthesis_top("soc"))

            def fake_prepare(command, cwd, log, env=None, check=True):
                self.assertEqual(env["CONFIG"], str(array.config_path))
                out = Path(command[-1])
                out.mkdir(parents=True, exist_ok=True)
                (out / "image.hex").write_text("00000000\n")
                return 0, ""

            with patch.object(gate_level, 'run_logged', side_effect=fake_prepare) as run_logged, \
                    patch.object(gate_level, 'implement', return_value={"netlist": str(source)}), \
                    patch.object(gate_level, 'simulate', return_value={"halt_cycle": 5}), \
                    patch.object(gate_level, 'compare_traces', return_value=[]), \
                    patch.object(gate_level, 'compare_images', return_value=[]):
                soc_reports = gate_level.run(array, "soc", root / 'soc-explicit', program=source,
                                             mode="functional", cpu_mhz=100, part="test")
                self.assertEqual(soc_reports[0]["status"], "passed")
                self.assertEqual(soc_reports[0]["tiles"], array.tile_records)
                run_logged.assert_called_once()
                saved = json.loads((root / 'soc-explicit/soc/gate_level.json').read_text())
                self.assertEqual(saved["tiles"], array.tile_records)
                self.assertEqual(saved["program"], str(source.resolve()))

                for scalar_scope in ("tile", "core"):
                    skipped = gate_level.run(array, scalar_scope, root / f'skip-{scalar_scope}',
                                             mode="functional", cpu_mhz=100, part="test")
                    self.assertEqual(skipped[0]["status"], "skipped")
                    self.assertIn(f"the {scalar_scope} netlist view requires a scalar SoC", skipped[0]["reason"])
                    self.assertIn("BOUNDARY=soc", skipped[0]["reason"])

            with patch.object(gate_level.bench_cases, 'prepare', return_value=({}, [], source)), \
                    patch.object(gate_level, 'implement', return_value={"netlist": str(source)}), \
                    patch.object(gate_level, 'simulate', return_value={"halt_cycle": 5}), \
                    patch.object(gate_level, 'compare_traces', return_value=[]), \
                    patch.object(gate_level, 'compare_images', return_value=[]):
                suite = gate_level.run(array, None, root / 'suite', mode="functional", cpu_mhz=100, part="test")
                passed = [report for report in suite if report["status"] == "passed"]
                skipped_scalar = [report for report in suite
                                  if report["status"] == "skipped" and "requires a scalar SoC" in report["reason"]]
                self.assertTrue(passed)
                self.assertTrue(all(report["scope"] == "soc" and report["tiles"] == array.tile_records
                                    for report in passed))
                self.assertTrue(skipped_scalar)

                explicit_program = gate_level.run(array, None, root / 'program-c', program=source,
                                                  mode="functional", cpu_mhz=100, part="test")
                self.assertEqual(explicit_program[0]["status"], "passed")
                self.assertEqual(explicit_program[0]["scope"], "soc")

    @unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
    def test_mixed_core_tile_array_skips_all_suite_cases_when_no_ram_case_applies(self):
        require_socs(fixture_path('mixed_cores'), fixture_path('upstream'))
        # The mixed cores share no M extension, and the added one has no
        # retirement stream, so every RAM case lacks something it needs.
        mixed_cores = Path(fixture_path('mixed_cores'))
        tiles = [str((mixed_cores.parent / tile).resolve()) for tile in tomllib.loads(mixed_cores.read_text())['tiles']]
        tiles.append(str(fixture_tile('upstream')))
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            manifest = root / 'mixed.toml'
            manifest.write_text(f"extends = {json.dumps(str(mixed_cores))}\n"
                                f'name = "mixed"\ntiles = {json.dumps(tiles)}\n')
            mixed = Layout(manifest, build_root=root / 'mixed')
            mixed_suite = gate_level.run(mixed, None, root / 'mixed-suite',
                                         mode="functional", cpu_mhz=100, part="test")
            self.assertTrue(mixed_suite)
            self.assertTrue(all(report["status"] == "skipped" for report in mixed_suite))


@unittest.skipUnless(shutil.which('verilator'), 'Verilator unavailable')
class ResetTests(unittest.TestCase):
    """Check that the comparison window starts on the first execution edge after reset."""

    def test_routed_reset_longer_than_a_period_preserves_the_first_execution_edge(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            result = subprocess.run(
                ['verilator', '--binary', '--timing', '--assert', '-Wno-fatal', '-j', '2',
                 '--top-module', 'gate_level_harness_tb', '--Mdir', str(root / 'model'), '-o', 'simulate',
                 str(gate_level.BENCHES / 'gate_level_harness.sv'),
                 str(gate_level.BENCHES / 'gate_level_harness_tb.sv')],
                capture_output=True, text=True, timeout=180)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            # 10 ns and 20 ns CPU periods both share the 10 ns peripheral clock.
            for period, record in ((10000, False), (20000, True)):
                with self.subTest(clock_period_ps=period, record=record):
                    result = subprocess.run(
                        [str(root / 'model/simulate'), f'+CLOCK_PERIOD_PS={period}',
                         f'+TRACE={root / "trace.txt"}', '+CYCLES=4', *(['+RECORD'] if record else [])],
                        capture_output=True, text=True, timeout=30)
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertIn('PASS: routed reset settles', result.stdout)
                    self.assertEqual('GATE_LEVEL_RETIRED' in result.stdout, record)


# Probe bench for the timing elaboration settings, written beside its SDF.
PULSE_FILTER_PROBE = r'''`timescale 1ps/1ps

// Three LUT1 buffers use synthetic SDF to check the GLS elaboration settings.
// A 124-ps cell path rejects pulses below 50 ps; a 124-ps wire transports them.
// Checks rejection of a 10-ps cell pulse and transmission of 10-ps wire and
// 60-ps cell pulses. INIT=2'b10 maps I0 directly to O. The Python runner supplies
// pulse_filter.sdf and Vivado's glbl module.
module pulse_filter_tb;
    localparam time PATH_DELAY = 124;
    localparam time SHORT_PULSE = 10;
    localparam time LONG_PULSE = 60;

    logic input_value = 1'b0;
    logic reject_trial = 1'b0;
    logic short_wire_seen = 1'b0;
    wire cell_output;
    wire wire_output;
    wire wire_start;

    LUT1 #(.INIT(2'b10)) cell_path (.I0(input_value), .O(cell_output));
    LUT1 #(.INIT(2'b10)) wire_source (.I0(input_value), .O(wire_start));
    LUT1 #(.INIT(2'b10)) wire_sink (.I0(wire_start), .O(wire_output));

    always @(cell_output) begin
        if (reject_trial && cell_output !== 1'b0) begin
            $fatal(1, "Cell PATHPULSE limit fails to reject a short pulse");
        end
    end

    always @(posedge wire_output) begin
        if (reject_trial) begin
            short_wire_seen = 1'b1;
        end
    end

    initial begin
        $sdf_annotate("pulse_filter.sdf");
        // Four path delays allow the initialized outputs to settle.
        #(4 * PATH_DELAY);
        reject_trial = 1'b1;
        input_value = 1'b1;
        #(SHORT_PULSE);
        input_value = 1'b0;
        #(2 * PATH_DELAY);
        reject_trial = 1'b0;
        if (!short_wire_seen || wire_output !== 1'b0 || cell_output !== 1'b0) begin
            $fatal(1, "Interconnect must transport the short pulse and settle");
        end

        input_value = 1'b1;
        #(LONG_PULSE);
        input_value = 1'b0;
        // Sample inside the transported pulse, one precision tick after arrival.
        #(PATH_DELAY - LONG_PULSE + 1);
        if (cell_output !== 1'b1 || wire_output !== 1'b1) begin
            $fatal(1, "Pulse above the cell rejection limit is lost");
        end
        #(LONG_PULSE);
        if (cell_output !== 1'b0 || wire_output !== 1'b0) begin
            $fatal(1, "Pulse outputs fail to return low");
        end
        $display("PASS: SDF cell filtering and interconnect transport");
        $finish;
    end
endmodule
'''


@unittest.skipUnless(all(shutil.which(name) for name in ('xvlog', 'xelab', 'xsim')),
                     'Vivado simulator unavailable')
class PulseTests(unittest.TestCase):
    """Check that the timing view distinguishes wire delay from cell pulse rejection."""

    def test_cell_rejection_preserves_short_wire_and_longer_cell_pulses(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            # Cell paths have an explicit 50-ps rejection threshold. Only the
            # interconnect contributes delay in the second path.
            (root / 'pulse_filter_tb.sv').write_text(PULSE_FILTER_PROBE)
            (root / 'pulse_filter.sdf').write_text('''
(DELAYFILE (SDFVERSION "3.0") (DESIGN "pulse_filter_tb") (DIVIDER /) (TIMESCALE 1ps)
  (CELL (CELLTYPE "LUT1") (INSTANCE cell_path)
    (DELAY (PATHPULSE (50.0)) (ABSOLUTE
      (IOPATH I0 O (124.0:124.0:124.0) (124.0:124.0:124.0)))))
  (CELL (CELLTYPE "LUT1") (INSTANCE wire_source)
    (DELAY (PATHPULSE (0.0)) (ABSOLUTE (IOPATH I0 O (0:0:0) (0:0:0)))))
  (CELL (CELLTYPE "LUT1") (INSTANCE wire_sink)
    (DELAY (PATHPULSE (0.0)) (ABSOLUTE (IOPATH I0 O (0:0:0) (0:0:0)))))
  (CELL (CELLTYPE "pulse_filter_tb") (INSTANCE) (DELAY (ABSOLUTE
    (INTERCONNECT wire_source/O wire_sink/I0 (124:124:124) (124:124:124)))))
)
''')
            commands = [
                [gate_level.tool('XVLOG', 'xvlog'), '-sv',
                 str(root / 'pulse_filter_tb.sv'), str(gate_level.glbl_source())],
                [gate_level.tool('XELAB', 'xelab'), '-debug', 'off', '--timescale', '1ns/1ps',
                 '-L', 'simprims_ver', '-L', 'secureip', *gate_level.TIMING_ELABORATION,
                 'work.pulse_filter_tb', 'work.glbl', '-s', 'snapshot'],
                [gate_level.tool('XSIM', 'xsim'), 'snapshot', '-R'],
            ]
            for command in commands:
                result = subprocess.run(command, cwd=root, capture_output=True, text=True, timeout=60)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn('PASS: SDF cell filtering and interconnect transport', result.stdout)


class GateLevelModelTests(unittest.TestCase):
    """Check that gate-level model keys, reuse and simulation dispatch."""

    def test_gls_entrypoint_reaches_the_tool_runner(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / 'program.asm'
            source.write_text('wfi\n')
            layout = SimpleNamespace(name='unit', config_path=root / 'unit.toml', memory={'ram_bytes': 65536},
                                     core={'entrypoints': {'core_gate_level': {}}})
            plan = {'profile': 'registered', 'bench': source, 'support': [], 'rtl': [], 'top': 'unit'}

            def prepare(command, **options):
                self.assertIn('prepare', command)
                output = Path(command[-1])
                output.mkdir()
                (output / 'image.hex').write_text('00000013\n')
                return 0, ''

            with patch.object(gate_level, 'scope_plan', return_value=plan), \
                    patch.object(gate_level, 'run_logged', side_effect=prepare) as process, \
                    patch.object(gate_level, 'implement', return_value={'netlist': str(source)}), \
                    patch.object(gate_level, 'simulate', return_value={}), \
                    patch.object(gate_level, 'compare_traces', return_value=[]), \
                    patch.object(gate_level, 'compare_images', return_value=[]):
                reports = gate_level.run(layout, 'core', root / 'gls', mode='functional',
                                         cpu_mhz=100, part='test-part', cycles=2, program=source)
            self.assertEqual(process.call_count, 1)
            self.assertEqual(reports[0]['status'], 'passed')

    def test_netlist_reuse_tracks_backend_version_executable_and_threads(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            executable = root / 'vivado'
            source = root / 'top.sv'
            manifest = root / 'soc.toml'
            executable.write_text('backend one\n')
            source.write_text('module top; endmodule\n')
            manifest.write_text('name = "unit"\n')
            layout = SimpleNamespace(files=[source], manifests=[manifest], build_root=root / 'build',
                                     synthesis_sources=lambda scope, architecture: [source])
            plan = {'rtl': [source], 'profile': 'registered', 'peripheral_ports': [], 'wrapper': 'top'}
            args = SimpleNamespace(mode='functional', cpu_mhz=50, part='test-part', threads=2, goal='fmax',
                                   effort='medium', architecture=Undeclared('test platform'))
            version = SimpleNamespace(stdout='Vivado version one')

            def synthesize(command, cwd, log, **options):
                (cwd / 'post_synth.dcp').write_bytes(b'checkpoint')
                return 0, ''

            def export(command, checkpoint, output, top, mode):
                output.mkdir(exist_ok=True)
                (output / 'netlist.v').write_text('module top; endmodule\n')

            with patch.dict('os.environ', {'VIVADO': str(executable)}), \
                    patch.object(implementation.subprocess, 'run', return_value=version), \
                    patch.object(gate_level, 'run_logged', side_effect=synthesize) as build, \
                    patch.object(gate_level, 'export_netlist', side_effect=export):
                first = gate_level.implement(layout, 'core', plan, args, root)
                same = gate_level.implement(layout, 'core', plan, args, root)
                self.assertEqual(first['key'], same['key'])
                self.assertEqual(build.call_count, 1)
                version.stdout = 'Vivado version two'
                changed_version = gate_level.implement(layout, 'core', plan, args, root)
                self.assertNotEqual(first['key'], changed_version['key'])
                args.threads = 4
                changed_threads = gate_level.implement(layout, 'core', plan, args, root)
                self.assertNotEqual(changed_version['key'], changed_threads['key'])
                executable.write_text('replacement backend executable\n')
                changed_executable = gate_level.implement(layout, 'core', plan, args, root)
                self.assertNotEqual(changed_threads['key'], changed_executable['key'])
                self.assertEqual(build.call_count, 4)
                # Layout files name only the portable memories, so the architecture's own files join the key.
                memory = root / 'memory.sv'
                memory.write_text('module memory; endmodule\n')
                args.architecture = Architecture(manifest, 'test platform', {'memory': memory})
                supplied = gate_level.implement(layout, 'core', plan, args, root)
                memory.write_text('module memory; logic edited; endmodule\n')
                edited = gate_level.implement(layout, 'core', plan, args, root)
                self.assertEqual(len({changed_executable['key'], supplied['key'], edited['key']}), 3)
                self.assertEqual(build.call_count, 6)

    def test_export_compresses_netlist_and_sdf_and_drops_stale_timing_artifacts(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            checkpoint = root / "post_route.dcp"
            netlist_dir = root / "netlist"
            netlist = b"module top; endmodule\n"
            sdf = b"timing data\n"

            def export(command, cwd, log, **options):
                (cwd / "netlist.v").write_bytes(netlist)
                if command[-1] == "timing":
                    (cwd / "netlist.sdf").write_bytes(sdf)
                return 0, ""

            with patch.object(gate_level, "run_logged", side_effect=export):
                for mode in ("timing", "functional"):
                    with self.subTest(mode=mode):
                        gate_level.export_netlist("vivado", checkpoint, netlist_dir, "top", mode)
                        self.assertEqual(gzip.decompress((netlist_dir / "netlist.v.gz").read_bytes()), netlist)
                        self.assertFalse((netlist_dir / "netlist.v").exists())
                        self.assertFalse((netlist_dir / "netlist.sdf").exists())
                        self.assertFalse(list(netlist_dir.glob("*.tmp")))
                        if mode == "timing":
                            self.assertEqual(gzip.decompress((netlist_dir / "netlist.sdf.gz").read_bytes()), sdf)
                        else:
                            self.assertFalse((netlist_dir / "netlist.sdf.gz").exists())

    def test_routed_core_scope_uses_shared_synthesis_and_creates_its_directories(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / 'top.sv'
            manifest = root / 'soc.toml'
            source.write_text('module top; endmodule\n')
            manifest.write_text('name = "unit"\n')
            layout = SimpleNamespace(files=[source], manifests=[manifest], build_root=root / 'build',
                                     synthesis_sources=lambda scope, architecture: [source])
            plan = {'rtl': [source], 'profile': 'registered', 'peripheral_ports': [], 'wrapper': 'top'}
            args = SimpleNamespace(mode='routed', cpu_mhz=50, part='test-part', threads=2, goal='fmax',
                                   effort='medium', architecture=Undeclared('test platform'))
            work = root / 'gls/core/implementation'

            def vivado(command, cwd, log, **options):
                if any(str(word).endswith('synthesize.tcl') for word in command):
                    (cwd / 'post_synth.dcp').write_bytes(b'checkpoint')
                elif 'constrain' in command:
                    Path(command[command.index('constrain') + 2]).write_bytes(b'constrained')
                else:
                    (cwd / 'timing.json').write_text('{"setup": 0.1, "hold": 0.1}')
                    (cwd / 'summary.txt').write_text('Worst setup slack: 0.1 ns\nWorst hold slack: 0.1 ns\n')
                    (cwd / 'post_route.dcp').write_bytes(b'routed')
                return 0, ''

            def export(command, checkpoint, output, top, mode):
                output.mkdir(exist_ok=True)
                (output / 'netlist.v').write_text('module top; endmodule\n')

            with patch.object(implementation, 'vivado_identity', return_value={'version': 'one'}), \
                    patch.object(gate_level, 'run_logged', side_effect=vivado), \
                    patch.object(gate_level, 'export_netlist', side_effect=export):
                result = gate_level.implement(layout, 'core', plan, args, work)
            self.assertEqual(result['synthesis'], str(root / 'build/synth/core'))
            self.assertEqual((result['strategy'], result['slack']), ('default', {'setup': 0.1, 'hold': 0.1}))
            self.assertTrue((work / 'route/post_route.dcp').is_file())
            self.assertFalse((work / 'route/gate_level_constrained.dcp').exists())

    def test_compressed_timing_netlist_reuses_route_and_cleans_passing_models(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "program.asm"
            source.write_text("wfi\n")
            manifest = root / "soc.toml"
            manifest.write_text('name = "unit"\n')
            layout = SimpleNamespace(name="unit", config_path=manifest, files=[source], manifests=[manifest],
                                     build_root=root / "build", memory={"ram_bytes": 4},
                                     core={"entrypoints": {"core_gate_level": {}}}, xsim_flags=lambda: [],
                                     peripheral_hz=100_000_000,
                                     synthesis_sources=lambda scope, architecture: [source])
            plan = {"rtl": [source], "profile": "registered", "peripheral_ports": [], "wrapper": "top",
                    "top": "top", "support": [], "bench": source}
            work = root / "gls/core"
            cached = work / "implementation/netlist"
            builds = []
            violation = False

            def process(command, cwd, log, **options):
                if "prepare" in command:
                    output = Path(command[-1])
                    output.mkdir(exist_ok=True)
                    (output / "image.hex").write_text("00000013\n")
                elif any(str(word).endswith("synthesize.tcl") for word in command):
                    builds.append("synthesis")
                    (cwd / "post_synth.dcp").write_bytes(b"checkpoint")
                elif "constrain" in command:
                    builds.append("constrain")
                    Path(command[command.index("constrain") + 2]).write_bytes(b"constrained")
                elif any(str(word).endswith("implement_checkpoint.tcl") for word in command):
                    builds.append("route")
                    (cwd / "timing.json").write_text('{"setup": 0.1, "hold": 0.1}')
                    (cwd / "summary.txt").write_text("Worst setup slack: 0.1 ns\nWorst hold slack: 0.1 ns\n")
                    (cwd / "post_route.dcp").write_bytes(b"routed")
                elif "netlist" in command:
                    builds.append("export")
                    (cwd / "netlist.v").write_text(f'$sdf_annotate("{cwd / "netlist.sdf"}",,,,"tool_control");\n')
                    (cwd / "netlist.sdf").write_text("timing data\n")
                elif command[0] == "xvlog":
                    if cwd.name == "netlist":
                        self.assertIn(cwd / "netlist.v", command)
                        self.assertIn('$sdf_annotate("netlist.sdf"', (cwd / "netlist.v").read_text())
                        self.assertEqual((cwd / "netlist.sdf").read_text(), "timing data\n")
                    (cwd / "xvlog.pb").touch()
                elif command[0] == "xelab":
                    (cwd / "xsim.dir").mkdir()
                    (cwd / ".Xil").mkdir()
                    (cwd / "xelab.pb").touch()
                    if cwd.name == "netlist":
                        (cwd / "timing_netlist.sdf").write_text("timing data\n")
                        log.write_text("SDF backannotation was successful\n")
                        return 0, log.read_text()
                elif command[0] == "xsim":
                    self.assertTrue((cwd / "xsim.dir").is_dir())
                    if cwd.name == "netlist":
                        self.assertTrue((cwd / "netlist.sdf").is_file())
                    (cwd / "snapshot.wdb").touch()
                    for plusarg in command:
                        if plusarg.startswith("TRACE="):
                            Path(plusarg.split("=", 1)[1]).write_text("1 0\n")
                        elif plusarg.startswith("DUMP="):
                            Path(plusarg.split("=", 1)[1]).write_text("00000000\n")
                    result = "GATE_LEVEL_WINDOW cycles=2\n"
                    failed_case = any("/bad_case/" in str(word) for word in command)
                    if cwd.name == "netlist" and (violation or failed_case):
                        result += "WARNING: Timing violation\n"
                    log.write_text(result)
                    return 0, result
                else:
                    self.fail(f"Unexpected command: {command}")
                log.write_text("")
                return 0, ""

            with patch.dict("os.environ", {"XVLOG": "xvlog", "XELAB": "xelab", "XSIM": "xsim"}), \
                    patch.object(implementation, "vivado_identity", return_value={"version": "one"}), \
                    patch.object(gate_level, "scope_plan", side_effect=lambda *args: plan.copy()), \
                    patch.object(gate_level, "glbl_source", return_value=root / "glbl.v"), \
                    patch.object(gate_level, "run_logged", side_effect=process):
                expected_builds = ["synthesis", "constrain", "route", "export"]
                for attempt in ("first", "reuse", "legacy", "missing_sdf", "damaged_netlist", "failed"):
                    with self.subTest(attempt=attempt):
                        violation = attempt == "failed"
                        if attempt == "legacy":
                            stamp = cached.parent / "implementation.json"
                            record = json.loads(stamp.read_text())
                            del record["netlist_checksum"]
                            stamp.write_text(json.dumps(record))
                            for path in cached.glob("*.gz"):
                                path.with_suffix("").write_bytes(gzip.decompress(path.read_bytes()))
                                path.unlink()
                            (work / "implementation/route/gate_level_constrained.dcp").touch()
                        elif attempt == "missing_sdf":
                            (cached / "netlist.sdf").unlink()
                            expected_builds.append("export")
                        elif attempt == "damaged_netlist":
                            archive = cached / "netlist.v.gz"
                            archive.write_bytes(archive.read_bytes()[:-8])
                            expected_builds.append("export")
                        reports = gate_level.run(layout, "core", root / "gls", mode="timing",
                                                 cpu_mhz=50, part="test", cycles=2, program=source,
                                                 architecture=Undeclared("test platform"))
                        self.assertEqual(builds, expected_builds)
                        suffix = "" if attempt == "legacy" else ".gz"
                        self.assertEqual(reports[0]["implementation"]["netlist"], str(cached / f"netlist.v{suffix}"))
                        self.assertEqual(reports[0]["status"], "failed" if violation else "passed")
                        self.assertFalse((work / "implementation/route/gate_level_constrained.dcp").exists())
                        for name in ("netlist.v.gz", "netlist.sdf.gz"):
                            self.assertEqual((cached / name).is_file(), attempt != "legacy")
                            self.assertEqual((cached / name.removesuffix(".gz")).is_file(), attempt == "legacy")
                        for name in ("REPORT.md", "gate_level.json", "image.hex"):
                            self.assertTrue((work / name).is_file())
                        for view in ("rtl", "netlist"):
                            run = work / "runs" / view
                            for name in ("xsim.dir", ".Xil", "xvlog.pb", "xelab.pb", "snapshot.wdb"):
                                self.assertEqual((run / name).exists(), violation)
                            for name in ("simulate.log", "compile.log", "dump.hex", "trace.txt"):
                                self.assertTrue((run / name).is_file())
                        for name in ("netlist.v", "netlist.sdf", "timing_netlist.sdf"):
                            self.assertEqual((work / "runs/netlist" / name).exists(), violation)
                violation = False
                bench = SimpleNamespace(top="top", runner={"gls_scope": "core"}, memory_latency=2)
                cases = [
                    ("top", bench, {"name": name, "programs": [{"source": source}]})
                    for name in ("good_case", "bad_case")
                ]
                with patch.object(gate_level, "selected_cases", return_value=cases), \
                        patch.object(gate_level, "skip_reason", return_value=None), \
                        patch.object(gate_level.bench_cases, "prepare", return_value=({}, [], source)):
                    reports = gate_level.run(layout, None, root / "gls", mode="timing",
                                             cpu_mhz=50, part="test", cycles=2)
                self.assertEqual([report["status"] for report in reports], ["passed", "failed"])
                # The failed case shares the successful case's model.
                kept = root / "gls/top/good_case/runs/netlist"
                self.assertTrue((kept / "xsim.dir").is_dir())
                self.assertTrue((kept / "netlist.sdf").is_file())
                self.assertTrue((root / "gls/top/bad_case/runs/netlist/simulate.log").is_file())

    def test_simulation_window_must_match_the_requested_cycle_count(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / 'top.sv'
            source.write_text('module top; endmodule\n')
            layout = SimpleNamespace(xsim_flags=lambda: [], peripheral_hz=50_000_000)
            plan = {'rtl': [source], 'support': [], 'bench': source, 'top': 'top'}
            args = SimpleNamespace(mode='functional', cpu_mhz=50, latency=2, max_cycles=100)
            with patch.object(gate_level, 'run_logged', return_value=(0, 'GATE_LEVEL_WINDOW cycles=9\n')):
                with self.assertRaisesRegex(RuntimeError, 'ended at cycle 9, expected 10'):
                    gate_level.simulate(layout, plan, args, root / 'wrong', view='rtl', image=source, cycles=10)
            with patch.object(gate_level, 'run_logged', return_value=(0, 'GATE_LEVEL_WINDOW cycles=10\n')):
                result = gate_level.simulate(layout, plan, args, root / 'correct', view='rtl', image=source, cycles=10)
                self.assertEqual(result['window_cycles'], 10)
            with patch.object(gate_level, 'run_logged', return_value=(1, 'GATE_LEVEL_WINDOW cycles=10\n')):
                with self.assertRaisesRegex(RuntimeError, 'simulation failed: exit 1'):
                    gate_level.simulate(layout, plan, args, root / 'failed', view='rtl', image=source, cycles=10)

    def test_the_report_says_whether_records_were_compared(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            layout = SimpleNamespace(peripheral_hz=50_000_000)
            args = SimpleNamespace(mode='functional', cpu_mhz=50, latency=2, max_cycles=100)
            for marker, line in (('GATE_LEVEL_RETIRED\n', '- Retirement records: compared\n'),
                                 ('', '- Retirement records: none compared; ')):
                with self.subTest(line=line), patch.object(gate_level, 'compile_view'), \
                        patch.object(gate_level, 'run_logged', return_value=(0, 'GATE_LEVEL_WINDOW cycles=10\n' + marker)):
                    rtl = gate_level.simulate(layout, {'top': 'top'}, args, root / 'rtl', view='rtl',
                                              image=root / 'image.hex', cycles=10)
                    report = {'soc': 'unit', 'scope': 'core', 'status': 'passed', 'mode': 'functional',
                              'cpu_mhz': 50, 'part': 'test', 'window_cycles': 10, 'rtl': rtl}
                    gate_level.write_report(root, {**report, 'mismatches': []})
                    self.assertIn(line, (root / 'REPORT.md').read_text())
                    # A run without a complete comparison claims nothing about the window or the records.
                    for result in ({}, {'mismatches': ['cycle 1: RTL 0 netlist 1']}):
                        gate_level.write_report(root, {**report, 'status': 'failed', **result})
                        self.assertNotRegex((root / 'REPORT.md').read_text(), 'Compared|Retirement')

    def test_snapshot_is_reused_between_cases_with_distinct_images(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            args = SimpleNamespace(mode='functional', cpu_mhz=100, latency=2, max_cycles=100, models={})
            plan = {'top': 'system_tb'}
            layout = SimpleNamespace(peripheral_hz=50_000_000)
            with patch.object(gate_level, 'compile_view') as compile_view, \
                    patch.object(gate_level, 'run_logged', return_value=(0, 'GATE_LEVEL_WINDOW cycles=10\n')) as run:
                for case in ('one', 'two'):
                    gate_level.simulate(layout, plan, args, root / case, view='rtl', image=root / f'{case}.hex', cycles=10)
            compile_view.assert_called_once()
            self.assertEqual([call.kwargs['cwd'] for call in run.call_args_list], [root / 'one'] * 2)
            self.assertIn(f'IMAGE={root / "two.hex"}', run.call_args.args[0])
            self.assertIn('PERIPHERAL_PERIOD_PS=20000', run.call_args.args[0])
            self.assertEqual(run.call_args.kwargs['log'], root / 'two' / 'simulate.log')


class SocObservationTests(unittest.TestCase):
    """Verify manifest-derived GLS SoC observation headers, connections and nibble counts."""

    def _check_headers(self, soc_layout):
        ports = soc_layout.assembly['peripheral_ports']
        slices, output_bits, nibbles = gls_peripheral_outputs(ports)
        observation = (soc_layout.generated / 'soc_gls_observation.vh').read_text()
        connections = (soc_layout.generated / 'soc_gls_connections.vh').read_text()
        self.assertIn(f'localparam int GLS_PERIPHERAL_OUTPUT_BITS = {output_bits};', observation)
        self.assertIn(f'localparam int GLS_PERIPHERAL_NIBBLES = {nibbles};', observation)
        self.assertIn(f'localparam int GLS_PERIPHERAL_TRACE_BITS = {nibbles * 4};', observation)
        if output_bits:
            self.assertIn('`define PRISM_GLS_HAS_PERIPHERAL_OUTPUTS', observation)
        else:
            self.assertNotIn('PRISM_GLS_HAS_PERIPHERAL_OUTPUTS', observation)
            self.assertNotIn('peripheral_output_wires', connections)
        for name, port in ports.items():
            if port['direction'] == 'input':
                self.assertIn(f".{name}({port['width']}'d{port['idle']}),", connections)
        for name, offset, width in slices:
            target = (f'peripheral_output_wires[{offset + width - 1}:{offset}]' if width > 1
                      else f'peripheral_output_wires[{offset}]')
            self.assertIn(f'.{name}({target}),', connections)
        plan = gate_level.scope_plan(soc_layout, 'soc')
        self.assertEqual(plan['peripheral_nibbles'], nibbles)
        if not soc_layout.multitile:
            self.assertEqual(gate_level.scope_plan(soc_layout, 'tile')['peripheral_nibbles'], 0)
        return output_bits, nibbles

    def _lint_synthesis_top_tb(self, soc_layout):
        verilator = shutil.which('verilator')
        if verilator is None:
            self.skipTest('verilator is not on PATH')
        plan = gate_level.scope_plan(soc_layout, 'soc')
        sources = [path for path in (*plan['rtl'], *gate_level.SUPPORT, plan['bench'])
                   if path.suffix in ('.sv', '.v')]
        command = [
            verilator, '--lint-only', '--timing', '-DPRISM_GATE_LEVEL_RTL',
            '-Wno-DECLFILENAME', '-Wno-UNUSEDSIGNAL', '-Wno-UNDRIVEN',
            '-Wno-UNUSEDPARAM', '-Wno-WIDTH', '-Wno-PINCONNECTEMPTY',
            '-Wno-PINMISSING', '-Wno-INITIALDLY', '-Wno-BLKSEQ',
            '--timescale-override', '1ns/1ps',
            *['-Wno-' + w for w in soc_layout.core.get('lint_waivers', [])],
            *soc_layout.verilator_flags(),
            f'-I{gate_level.BENCHES}',
            '--top-module', plan['top'],
            *map(str, sources),
        ]
        result = subprocess.run(command, cwd=soc_layout.root, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr or result.stdout)

    def _temp_soc(self, root, name, peripherals_block):
        base_text = soc_text(fixture_path('scalar'))
        header = base_text.split('\n[peripherals.', 1)[0]
        # Replace boot_service in place at top level so missing console devices do not fail validation.
        lines = ['boot_service = false' if line.startswith('boot_service =') else line
                 for line in header.splitlines()]
        lines.append(peripherals_block)
        manifest = root / 'configs' / f'{name}.toml'
        manifest.parent.mkdir(parents=True, exist_ok=True)
        manifest.write_text('\n'.join(lines) + '\n')
        return manifest

    def test_scalar_and_extended_socs_observe_all_peripheral_outputs(self):
        scalar = Layout(fixture_path('scalar'))
        scalar_bits, scalar_nibbles = self._check_headers(scalar)
        self.assertGreater(scalar_bits, 4)
        self.assertEqual(scalar_nibbles, (scalar_bits + 3) // 4)
        self._lint_synthesis_top_tb(scalar)

        extended = Layout(fixture_path('extended_devices'))
        extended_bits, extended_nibbles = self._check_headers(extended)
        self.assertGreater(extended_bits, scalar_bits)
        self.assertEqual(extended_nibbles, (extended_bits + 3) // 4)

    def test_zero_and_unaligned_peripheral_outputs_elaborate_cleanly(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            copy_configs(root)
            for name in ('source', 'verification', 'testbench', 'scripts'):
                (root / name).symlink_to(gate_level.ROOT / name, target_is_directory=True)
            with patch.object(layout_module, 'ROOT', root):
                empty_manifest = self._temp_soc(root, 'zero_outputs', '')
                empty_layout = Layout(empty_manifest)
                empty_bits, empty_nibbles = self._check_headers(empty_layout)
                self.assertEqual((empty_bits, empty_nibbles), (0, 0))
                self._lint_synthesis_top_tb(empty_layout)

                # Keep only the first peripheral with an odd (non-nibble-aligned) output width.
                scalar = Layout(fixture_path('scalar'))
                one_bit_device = next(
                    device for device in scalar.peripherals
                    if sum(device['data']['ports'][pin]['width']
                           for pin in device['connections']
                           if device['data']['ports'][pin]['direction'] == 'output') % 4 != 0
                )
                connections = ', '.join(f'{pin} = "{sig}"' for pin, sig in one_bit_device['connections'].items())
                block = (
                    f"\n[peripherals.{one_bit_device['name']}]\n"
                    f'component = "{one_bit_device["path"]}"\n'
                    f'region = "{one_bit_device["region"]}"\n'
                    f'interrupt = false\n'
                    f'connections = {{ {connections} }}\n'
                )
                odd_manifest = self._temp_soc(root, 'odd_outputs', block)
                odd_layout = Layout(odd_manifest)
                odd_bits, odd_nibbles = self._check_headers(odd_layout)
                self.assertNotEqual(odd_bits % 4, 0)
                self.assertEqual(odd_nibbles, (odd_bits + 3) // 4)
                self._lint_synthesis_top_tb(odd_layout)


if __name__ == "__main__":
    unittest.main()
