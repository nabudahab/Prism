"""Check that bench-description parameters reach every tool path that elaborates a bench.

Writes parameter_probe_tb outside the checkout. FIRST and the comma-continued
SECOND are overridable parameters of the top; COMMENT_ONLY appears only in a
comment, HELPER belongs to an instantiated helper module and LOCAL is a
localparam. lint() runs on configs/base.toml; make sim runs a bench description
with Verilator and, when installed, Xsim. Checks: the accepted overrides
elaborate in lint and print PASS in both simulators with LOCAL unchanged; each
other name fails with Verilator's not-found diagnostic before simulation
starts, and on Xsim before Xsim compiles; an outside-checkout bench path is
displayed as given; the runner rejects an option while another runner holds
the artifact store.
Run: PYTHONPATH=.:verification python3 -m unittest tests.test_bench_parameters
"""
import fcntl
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

from scripts import workflow
from tests.soc_inputs import fixture_path
from scripts.build.layout import Layout
from scripts.build.lint import lint

ROOT = Path(__file__).resolve().parents[1]
BASE = fixture_path('scalar')
VERILATOR = os.environ.get('VERILATOR', 'verilator')
HAS_XSIM = all(shutil.which(os.environ.get(variable, default))
               for variable, default in (('XVLOG', 'xvlog'), ('XELAB', 'xelab'), ('XSIM', 'xsim')))
ACCEPTED = {'FIRST': 5, 'SECOND': 6}
REJECTED = {'NONEXIST': 1, 'COMMENT_ONLY': 1, 'HELPER': 7, 'LOCAL': 9}
NOT_FOUND = 'Parameters from the command line were not found in the design: '
BENCH = '''// parameter COMMENT_ONLY = 1
module parameter_probe_unit #(parameter int HELPER = 1) (output int value);
    assign value = HELPER;
endmodule

module parameter_probe_tb #(
    parameter int FIRST = 1,
    SECOND = 2
);
    localparam int LOCAL = 3;
    int helper_value;

    parameter_probe_unit unit(.value(helper_value));

    if (FIRST != 5 || SECOND != 6) begin : override_missing
        $error("FIRST=5 SECOND=6 overrides were not applied");
    end

    initial begin
        #1;
        if (FIRST == 5 && SECOND == 6 && LOCAL == 3 && helper_value == 1) begin
            $display("PASS: FIRST=%0d SECOND=%0d LOCAL=%0d", FIRST, SECOND, LOCAL);
        end
        else begin
            $display("FAIL: FIRST=%0d SECOND=%0d LOCAL=%0d HELPER=%0d", FIRST, SECOND, LOCAL, helper_value);
        end
        $finish;
    end
endmodule
'''


@unittest.skipUnless(shutil.which(VERILATOR), 'Verilator unavailable')
class BenchParameterTests(unittest.TestCase):
    """Check consistent override validation before simulation or lint starts."""

    def setUp(self):
        outside = tempfile.TemporaryDirectory(prefix='prism-bench-parameters-')
        self.addCleanup(outside.cleanup)
        self.outside = Path(outside.name).resolve()
        self.assertFalse(self.outside.is_relative_to(ROOT))
        self.source = self.outside / 'parameter_probe_tb.sv'
        self.source.write_text(BENCH)
        # Simulation output must stay below build/ for the artifact store.
        (ROOT / 'build').mkdir(exist_ok=True)
        output = tempfile.TemporaryDirectory(prefix='prism-bench-parameters-', dir=ROOT / 'build')
        self.addCleanup(output.cleanup)
        self.output = Path(output.name)

    def description(self, name, parameters):
        path = self.outside / f'{name}.toml'
        lines = [f'source = "{self.source.name}"', '[parameters]', *(f'{k} = {v}' for k, v in parameters.items())]
        path.write_text('\n'.join(lines) + '\n')
        return path

    def test_lint_applies_overrides_and_rejects_other_names(self):
        layout = Layout(BASE)

        def run(command, cwd):
            result = subprocess.run(command, cwd=cwd, capture_output=True, text=True, timeout=300)
            if result.returncode:
                raise subprocess.CalledProcessError(result.returncode, command, result.stdout, result.stderr)

        lint(layout, self.source, 'parameter_probe_tb', run=run, parameters=ACCEPTED)
        with self.assertRaises(subprocess.CalledProcessError) as caught:
            lint(layout, self.source, 'parameter_probe_tb', run=run)
        self.assertIn('overrides were not applied', caught.exception.stderr)
        for name, value in {'NONEXIST': REJECTED['NONEXIST']}.items():
            with self.subTest(name=name), self.assertRaises(subprocess.CalledProcessError) as caught:
                lint(layout, self.source, 'parameter_probe_tb', run=run, parameters={**ACCEPTED, name: value})
            self.assertIn(NOT_FOUND + name, caught.exception.stderr)

    def simulate(self, simulator, name, parameters):
        environment = {key: value for key, value in os.environ.items() if key not in workflow.MAKE_STATE}
        return subprocess.run([sys.executable, 'scripts/workflow.py', 'sim', str(BASE),
                               f'BENCH={self.description(name, parameters)}', f'SIMULATOR={simulator}',
                               f'OUTPUT={self.output / f"{simulator}-{name}"}'],
                              cwd=ROOT, env=environment, capture_output=True, text=True, timeout=900)

    def check_simulator(self, simulator, rejecting_stage):
        result = self.simulate(simulator, 'accepted', ACCEPTED)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('PASS: FIRST=5 SECOND=6 LOCAL=3', result.stdout)
        self.assertIn(f'compile: {self.source}\n', result.stdout)
        rejected = REJECTED if simulator == 'xsim' else {'NONEXIST': REJECTED['NONEXIST']}
        for name, value in rejected.items():
            with self.subTest(simulator=simulator, name=name):
                result = self.simulate(simulator, name, {**ACCEPTED, name: value})
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(NOT_FOUND + name, result.stdout)
                self.assertIn(f'FAILED: {rejecting_stage};', result.stdout)
                self.assertNotIn('PASS:', result.stdout)
                if rejecting_stage == 'preflight':
                    self.assertNotIn('compile:', result.stdout)

    def test_verilator_simulation_applies_overrides_and_rejects_other_names(self):
        self.check_simulator('verilator', 'compile')

    def runtime_case_description(self):
        self.source.write_text('''module parameter_probe_tb #(parameter string CASE = "", parameter int FIRST = 1, SECOND = 2);
    initial begin
        string selection;
        selection = CASE;
        if (CASE == "") begin
            if (!$value$plusargs("case=%s", selection)) begin
                $fatal(1, "Missing runtime case");
            end
        end
        $display("PASS %s FIRST=%0d SECOND=%0d", selection, FIRST, SECOND);
        $finish;
    end
endmodule
''')
        description = self.outside / 'runtime.toml'
        description.write_text(
            f'source = "{self.source.name}"\n'
            '[[cases]]\nname = "first"\ncase = ""\nplusargs = ["+case=first"]\n'
            '[cases.parameters]\nFIRST = 5\nSECOND = 6\n'
            '[[cases]]\nname = "second"\ncase = ""\nplusargs = ["case=second"]\n'
            '[cases.parameters]\nSECOND = 6\nFIRST = 5\n')
        return description

    def test_runtime_cases_reuse_model_across_case_runs(self):
        description = self.runtime_case_description()
        environment = {key: value for key, value in os.environ.items() if key not in workflow.MAKE_STATE}
        for name in ('first', 'second'):
            result = subprocess.run([sys.executable, 'scripts/workflow.py', 'sim', str(BASE),
                                     f'BENCH={description}', f'CASE={name}',
                                     f'OUTPUT={self.output / name}'],
                                    cwd=ROOT, env=environment, capture_output=True, text=True, timeout=900)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn(f'PASS {name} FIRST=5 SECOND=6', result.stdout)
            if name == 'first':
                self.assertIn('Building model ', result.stdout)
            else:
                self.assertNotIn('Building model ', result.stdout)

    def test_standalone_runtime_cases_reuse_a_relocated_output(self):
        description = self.runtime_case_description()
        device = self.outside / 'probe.sv'
        device.write_text('module probe; endmodule\n')
        component = self.outside / 'component.toml'
        component.write_text('test_dirs = ["."]\nunit_tests = ["parameter_probe_tb"]\n'
                             '[entrypoints.probe]\ntop = "probe"\nfiles = ["probe.sv"]\n')
        output = self.output / 'relocated'
        environment = {key: value for key, value in os.environ.items() if key not in workflow.MAKE_STATE}
        for name in ('first', 'second'):
            result = subprocess.run([sys.executable, 'scripts/workflow.py', 'sim', str(component),
                                     f'BENCH={description}', f'CASE={name}', f'OUTPUT={output}'],
                                    cwd=ROOT, env=environment, capture_output=True, text=True, timeout=900)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            log = output / self.source.stem / name / (self.source.stem + '.log')
            self.assertIn(f'PASS {name} FIRST=5 SECOND=6', log.read_text())
            self.assertEqual('Building model ' in result.stdout, name == 'first')

    def test_unconsumed_memory_latency_is_rejected_before_tools(self):
        description = self.outside / 'latency.toml'
        description.write_text(f'source = "{self.source}"\nmemory_latency = 7\n'
                               '[parameters]\nFIRST = 5\nSECOND = 6\n')
        command = [sys.executable, 'scripts/workflow.py', 'sim', str(BASE), f'BENCH={description}']
        result = subprocess.run(command, cwd=ROOT, capture_output=True, text=True, timeout=30)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('requires runner.accepts_latency', result.stdout + result.stderr)
        self.assertNotIn('compile:', result.stdout)
        self.assertNotIn('PASS:', result.stdout)

    def test_rejected_option_does_not_wait_for_the_artifact_store(self):
        # This test holds the lock of a private store, standing in for another runner.
        store = self.output / 'store'
        store.mkdir()
        environment = {key: value for key, value in os.environ.items()
                       if key not in workflow.MAKE_STATE and key != 'PRISM_VERIFY_SESSION'}
        environment['PRISM_VERIFY_ROOT'] = str(store)
        with (store / '.lock').open('a') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            result = subprocess.run([sys.executable, 'scripts/run_sv_test.py', str(self.source),
                     '--config', str(BASE), '--latency', '7'],
                                    cwd=ROOT, env=environment, capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn('requires runner.accepts_latency', result.stderr)

    @unittest.skipUnless(HAS_XSIM, 'Xsim unavailable')
    def test_xsim_preflight_rejects_names_before_xsim_compiles(self):
        self.check_simulator('xsim', 'preflight')


if __name__ == '__main__':
    unittest.main()
