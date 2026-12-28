"""Exercise owned model paths, compaction, model reuse, store limits, live logs and retention.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_artifact_models
Synthetic compiler outputs isolate artifact policy from Verilator behavior.
"""
import contextlib
import hashlib
import io
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from scripts import sim_app
from scripts.build import artifacts


class ModelArtifactTests(unittest.TestCase):
    """Exercise artifact ownership, cache compaction and protected output aliases."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='prism-model-policy-')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        environment = patch.dict(os.environ, {
            'PRISM_VERIFY_ROOT': str(self.root / 'store'),
            'PRISM_VERIFY_BUDGET_MIB': '16',
            'PRISM_VERIFY_KEEP_MODELS': '0',
        })
        environment.start()
        self.addCleanup(environment.stop)

    def compiler(self, model):
        program = '''from pathlib import Path
import sys
model = Path(sys.argv[-1])
(model / 'Vtop.cpp').write_text('source')
(model / 'Vtop__pch.h.fast.gch').write_bytes(b'p' * 1024 * 1024)
(model / 'Vtop.mk').write_text('makefile')
for name in ('stABC123', 'other.gch', 'other.o', 'other.a', 'other.cpp', 'other.h', 'other.mk', 'other.d', 'unknown'):
    (model / name).write_bytes(b'p' * 1024)
for name in ('.deps', 'obj_dir'):
    (model / name).mkdir()
    (model / name / 'artifact').touch()
(model / 'Vtop__ver.d').write_text(f'{model}/Vtop.cpp : {model}/Vtop.mk')
(model / 'simulate').write_text('#!/bin/sh\\nexit 0\\n')
(model / 'simulate').chmod(0o755)
(model / 'Vtop').write_text('default linked binary')
(model / 'Vtop').chmod(0o755)
'''
        return [sys.executable, '-c', program, '--binary', '--Mdir', str(model)]

    def test_fresh_external_model_is_managed_and_compacted_without_losing_binaries(self):
        output = self.root / 'results'
        output.mkdir()
        (output / 'summary.txt').write_text('keep result')
        with artifacts.session() as budget:
            model = budget.bind(output / 'model', generated=True)
            self.assertTrue(model.is_symlink())
            self.assertTrue(model.resolve().is_relative_to(budget.root / 'outputs'))
            artifacts.execute(self.compiler(model), output / 'compile.log')
            self.assertFalse(list(model.glob('*.gch')))
            self.assertFalse((model / 'Vtop.cpp').exists())
            self.assertTrue((model / 'simulate').is_file())
            self.assertTrue((model / 'Vtop').is_file())
            # The dependency list decides later reuse, so compaction keeps it.
            self.assertTrue((model / 'Vtop__ver.d').is_file())
            self.assertEqual({p.name for p in model.iterdir()},
                             {'.binding.json', 'Vtop__ver.d', 'simulate', 'Vtop'})
            self.assertEqual((model / 'simulate').read_text(), '#!/bin/sh\nexit 0\n')
            subprocess.run([model / 'simulate'], check=True)
        self.assertEqual((output / 'summary.txt').read_text(), 'keep result')
        self.assertLess(artifacts.size(self.root / 'store'), 1024 * 1024)

    def test_clear_model_preserves_caller_inputs_but_removes_build_outputs(self):
        model = self.root / 'model'
        model.mkdir()
        preserved = {'inputs.sha256', 'build.stamp', 'build.log', 'report.json', 'caller.txt'}
        for name in preserved | {'Vtop', 'custom-output', 'stABC123', 'other.gch', 'unknown'}:
            (model / name).touch()
        (model / 'generated').mkdir()
        (model / 'generated' / 'settings.h').touch()
        (model / 'obj_dir').mkdir()
        artifacts.clear_model(model, ['verilator', '-o', 'custom-output'])
        self.assertEqual({p.name for p in model.iterdir()}, preserved | {'generated'})
        self.assertTrue((model / 'generated' / 'settings.h').is_file())

    def test_failed_or_timed_out_build_discards_incomplete_models(self):
        for keep in ('0', '1'):
            for failure, suffix in ((RuntimeError, 'raise SystemExit(1)'),
                                    (subprocess.TimeoutExpired, 'import time; time.sleep(30)')):
                with self.subTest(keep=keep, failure=failure), \
                        patch.dict(os.environ, PRISM_VERIFY_KEEP_MODELS=keep), artifacts.session() as budget:
                    model = budget.bind(self.root / f'model-{keep}-{failure.__name__}', generated=True)
                    command = self.compiler(model)
                    command[2] += suffix + '\n'
                    command[-2:-2] = ['-o', 'simulate']
                    with self.assertRaises(failure):
                        artifacts.execute(command, model / 'build.log', timeout=.5)
                    self.assertTrue((model / 'build.log').is_file())
                    for name in ('stABC123', 'other.gch', 'Vtop.cpp', 'simulate', 'Vtop__ver.d'):
                        self.assertEqual((model / name).exists(), keep == '1')

    @unittest.skipUnless(shutil.which('cc') and shutil.which('strip'), 'needs cc and strip')
    def test_compaction_strips_elf_and_keeps_it_executable(self):
        with artifacts.session() as budget:
            model = budget.bind(self.root / 'model', generated=True)
            source = self.root / 'fixture.c'
            source.write_text('int main(void) { return 0; }\n')
            binary = model / 'simulate'
            subprocess.run(['cc', '-g', source, '-o', binary], check=True)
            before = binary.stat().st_size
            artifacts.compact_model(model)
            self.assertLess(binary.stat().st_size, before)
            subprocess.run([binary], check=True)

    def test_deduplicated_binaries_count_once_and_blobs_follow_the_last_reference(self):
        budget = artifacts.store()
        models = [budget.root / 'outputs' / name for name in ('first', 'second')]
        contents = b'fixture' * (1024 * 1024)
        for model in models:
            model.mkdir()
            binary = model / 'simulate'
            binary.write_bytes(contents)
            binary.chmod(0o755)
            artifacts.compact_model(model)
        first, second = (model / 'simulate' for model in models)
        blob = budget.root / 'blobs' / hashlib.sha256(contents).hexdigest()
        self.assertTrue(first.samefile(second))
        self.assertTrue(first.samefile(blob))
        self.assertEqual(blob.stat().st_nlink, 3)
        used, count = artifacts.measure(budget.root)
        self.assertEqual(used, sum(Path(directory).stat().st_blocks * 512
                                   for directory, _, _ in os.walk(budget.root)) + blob.stat().st_blocks * 512)
        self.assertEqual(count, sum(1 + len(files) for _, _, files in os.walk(budget.root)))
        # Removing one reference frees directory blocks, not the shared binary.
        os.utime(models[0], (1, 1))
        budget.target = used - blob.stat().st_blocks * 512 // 2
        budget.check()
        self.assertFalse(first.exists())
        self.assertFalse(second.exists())
        self.assertFalse(blob.exists())
        self.assertLessEqual(artifacts.size(budget.root), budget.target)

    def test_blob_collection_preserves_references_and_removes_orphans_without_eviction(self):
        budget = artifacts.store()
        models = [budget.root / 'outputs' / name for name in ('first', 'second')]
        for model in models:
            model.mkdir()
            binary = model / 'simulate'
            binary.write_text('#!/bin/sh\nexit 0\n')
            binary.chmod(0o755)
            artifacts.compact_model(model)
        blob, = (budget.root / 'blobs').iterdir()
        shutil.rmtree(models[0])
        budget.check()
        self.assertEqual(blob.stat().st_nlink, 2)
        shutil.rmtree(models[1])
        budget.check()
        self.assertFalse(blob.exists())

    def test_deduplication_falls_back_when_hardlinks_are_unavailable(self):
        with artifacts.session() as budget:
            model = budget.bind(self.root / 'model', generated=True)
            binary = model / 'simulate'
            binary.write_text('#!/bin/sh\nexit 0\n')
            binary.chmod(0o755)
            with patch.object(artifacts.os, 'link', side_effect=OSError('hardlinks unavailable')):
                artifacts.compact_model(model)
            subprocess.run([binary], check=True)
            self.assertFalse(list((budget.root / 'blobs').iterdir()))

    def test_compiler_flags_default_to_light_optimization_and_honor_overrides(self):
        with patch.dict(os.environ, {}, clear=True):
            self.assertEqual(artifacts.compiler_flags(), [
                '-MAKEFLAGS', 'CXX=g++', '-MAKEFLAGS', 'LINK=g++',
                '-MAKEFLAGS', 'OPT_FAST=-O1', '-MAKEFLAGS', 'OPT_SLOW=-O0',
            ])
            self.assertIn('OPT_FAST=-O0', artifacts.compiler_flags(opt_fast='-O0'))
            with patch.dict(os.environ, OPT_FAST='-O3', OPT_SLOW=''):
                flags = artifacts.compiler_flags()
                self.assertIn('OPT_FAST=-O3', flags)
                self.assertIn('OPT_SLOW=', flags)
                self.assertNotIn('OPT_FAST=-O1', flags)
            with patch.dict(os.environ, MAKEFLAGS='-- OPT_FAST=-O0 OPT_SLOW=-O2'):
                flags = artifacts.compiler_flags()
                self.assertEqual(flags, ['-MAKEFLAGS', 'CXX=g++', '-MAKEFLAGS', 'LINK=g++'])
                self.assertEqual(artifacts.verilator_environment()['MAKEFLAGS'], '-- OPT_FAST=-O0 OPT_SLOW=-O2')

    def test_incremental_mode_retains_compile_inputs(self):
        with patch.dict(os.environ, PRISM_VERIFY_KEEP_MODELS='1'):
            with artifacts.session() as budget:
                model = budget.bind(self.root / 'results/model', generated=True)
                artifacts.execute(self.compiler(model), self.root / 'compile.log')
                self.assertTrue(list(model.glob('*.gch')))
                self.assertTrue((model / 'Vtop.cpp').is_file())
                self.assertTrue((model / 'Vtop.mk').is_file())

    def test_unmanaged_directory_foreign_symlink_and_source_path_are_preserved(self):
        directory = self.root / 'unmanaged'
        directory.mkdir()
        (directory / 'user-data').write_text('preserve')
        link = self.root / 'foreign'
        link.symlink_to(directory, target_is_directory=True)
        with artifacts.session() as budget:
            with self.assertRaisesRegex(ValueError, 'already exists'):
                budget.bind(directory, generated=True)
            with self.assertRaisesRegex(ValueError, 'outside its managed location'):
                budget.bind(link, generated=True)
            with self.assertRaisesRegex(ValueError, 'maintained sources'):
                budget.bind(artifacts.ROOT / 'source/model', generated=True)
        self.assertEqual((directory / 'user-data').read_text(), 'preserve')
        self.assertEqual(link.resolve(), directory)

    def test_switch_store_rebinds_an_idle_or_dangling_output(self):
        for removed in (False, True):
            with self.subTest(removed=removed), patch.object(artifacts, 'ROOT', self.root / 'checkout'):
                alias = artifacts.ROOT / 'build' / f'output-{removed}'
                with artifacts.session() as old:
                    old.bind(alias)
                    previous = alias.readlink()
                    (alias / 'result').write_text('old result')
                if removed:
                    shutil.rmtree(old.root)
                with patch.dict(os.environ, PRISM_VERIFY_ROOT=str(self.root / 'other')):
                    with artifacts.session() as current:
                        current.bind(alias)
                        self.assertEqual(alias.readlink(), current.root / 'outputs' / previous.name)
                        self.assertTrue(alias.is_dir())
                        self.assertFalse((alias / 'result').exists())
                if not removed:
                    self.assertEqual((previous / 'result').read_text(), 'old result')
                    old.remove(previous)
                    self.assertTrue(alias.is_dir())

    def test_switch_store_preserves_protected_output(self):
        with patch.object(artifacts, 'ROOT', self.root / 'checkout'):
            alias = artifacts.ROOT / 'build/output'
            with artifacts.session() as old:
                old.bind(alias)
                previous = alias.readlink()
                (old.root / 'active' / previous.name).rename(old.root / 'active' / 'other-marker')
                with patch.dict(os.environ, PRISM_VERIFY_ROOT=str(self.root / 'other')):
                    with self.assertRaises(ValueError) as error:
                        artifacts.store().bind(alias)
                self.assertIn(str(old.root), str(error.exception))
                self.assertEqual(alias.readlink(), previous)

    def test_switch_store_rejects_key_for_different_alias(self):
        with patch.object(artifacts, 'ROOT', self.root / 'checkout'):
            alias = artifacts.ROOT / 'build/output'
            with artifacts.session() as old:
                other = old.bind(alias.with_name('other'))
            alias.symlink_to(other.readlink())
            with patch.dict(os.environ, PRISM_VERIFY_ROOT=str(self.root / 'other')):
                with self.assertRaisesRegex(ValueError, 'outside its managed location'):
                    artifacts.store().bind(alias)
            self.assertEqual(alias.readlink(), other.readlink())

    def test_budget_failure_removes_only_the_active_owned_model(self):
        output = self.root / 'results'
        output.mkdir()
        (output / 'summary.txt').write_text('preserve')
        with self.assertRaises(artifacts.BudgetExceeded):
            with artifacts.session() as budget:
                model = budget.bind(output / 'model', generated=True)
                command = [sys.executable, '-c',
                           'from pathlib import Path; import sys; '
                           'Path(sys.argv[1]).write_bytes(b"x" * (20 * 1024 * 1024))',
                           str(model / 'large')]
                artifacts.execute(command, output / 'compile.log')
        self.assertFalse((output / 'model').exists())
        self.assertEqual((output / 'summary.txt').read_text(), 'preserve')

    def test_live_application_uart_is_bounded_without_interpreting_app_text_as_a_failure(self):
        output = self.root / 'results'
        output.mkdir()
        binary = output / 'simulate'
        binary.write_text('#!' + sys.executable + '\n'
                          'import sys\n'
                          'print("FAIL is application data", flush=True)\n'
                          'sys.stdout.write("x" * 1000000)\n'
                          'print("\\nPASS: application")\n')
        binary.chmod(0o755)
        console = io.StringIO()
        with artifacts.session(), contextlib.redirect_stdout(console):
            tail = sim_app.execute([binary], output, output / 'simulate.log', live=True)
        self.assertTrue(tail.error_seen)
        self.assertIn('FAIL is application data', console.getvalue())
        self.assertIn('PASS: application', (output / 'simulate.log').read_text())
        self.assertNotIn('FAIL is application data', (output / 'simulate.log').read_text())
        self.assertEqual((output / 'simulate.log').stat().st_size, artifacts.LOG_LIMIT)

    def test_keep_mode_rebuilds_a_compacted_cache_before_reusing_compile_inputs(self):
        directory = self.root / 'model'
        directory.mkdir()
        bench = self.root / 'bench.sv'
        bench.write_text('module bench; endmodule\n')
        command = ['verilator', '--binary', '--Mdir', directory]

        def compiled(*args, **kwargs):
            (directory / 'simulate').write_text('binary')
            (directory / 'simulate').chmod(0o755)
            (directory / 'Vtop.mk').write_text('makefile')
            (directory / 'Vtop__ver.d').write_text(f'{directory}/Vtop.cpp : {bench}\n')
            artifacts.compact_model(directory)

        additional = self.root / 'bindings.vh'
        additional.write_text('first binding')
        with patch.object(artifacts, 'execute', side_effect=compiled) as compile_command:
            artifacts.compile_model(command, self.root / 'compile.log', inputs=[additional])
            fingerprint = (directory / 'inputs.sha256').read_text()
            artifacts.compile_model(command, self.root / 'compile.log', inputs=[additional])
            self.assertEqual(compile_command.call_count, 1)
            with patch.dict(os.environ, PRISM_VERIFY_KEEP_MODELS='1'):
                artifacts.compile_model(command, self.root / 'compile.log', inputs=[additional])
                self.assertEqual((directory / 'inputs.sha256').read_text(), fingerprint)
                self.assertEqual(compile_command.call_count, 2)
                artifacts.compile_model(command, self.root / 'compile.log', inputs=[additional])
                self.assertEqual(compile_command.call_count, 2)
                additional.write_text('different binding')
                artifacts.compile_model(command, self.root / 'compile.log', inputs=[additional])
                self.assertEqual(compile_command.call_count, 3)

    RUNNERS = ('shared', 'minimal-benchmark', 'benchmark')

    def runner_fixture(self, runner, fixtures):
        """One model builder (compile_model or a benchmark runner) on a one-source layout.

        Returns the source, the model's binary, the module whose execute the
        builder calls, a function that builds and the fake build's side effect."""
        from verification import benchmark, minimal_benchmark

        root = self.root / runner
        root.mkdir()
        source = root / 'source.sv'
        source.write_text('first inputs')
        generated = root / 'generated'
        generated.mkdir()
        (generated / 'tile_selection.vh').write_text('selection')
        layout = SimpleNamespace(files=[source], manifests=[], generated=generated,
                                 memory={'ram_bytes': 65536},
                                 verify_dir=root / 'verify', verilator_flags=lambda: [],
                                 bench=lambda name: source, bench_parameters=lambda bench: {},
                                 synthesis_sources=lambda *args, **kwargs: [])
        model = root / ('model-lat1' if runner == 'minimal-benchmark' else 'model')
        model.mkdir(parents=True)
        binary = model / 'simulate'

        def linked(*args, **kwargs):
            binary.write_text(source.read_text())
            (model / 'Vsource__ver.d').write_text(f'{binary} : {source}\n')

        module = {'shared': artifacts, 'minimal-benchmark': minimal_benchmark, 'benchmark': benchmark}[runner]
        if runner == 'benchmark':
            fixtures.enter_context(patch.object(module, 'LAYOUT', layout))

        def build():
            if runner == 'shared':
                artifacts.compile_model(['verilator', '--binary', '--Mdir', model], root / 'compile.log')
            elif runner == 'minimal-benchmark':
                minimal_benchmark.build_model(layout, root)
            else:
                benchmark.build_model(root)
        return source, binary, module, build, linked

    def test_interrupted_rebuild_cannot_reuse_a_binary_under_its_previous_identity(self):
        for runner in self.RUNNERS:
            with self.subTest(runner=runner), contextlib.ExitStack() as fixtures:
                source, binary, module, build, linked = self.runner_fixture(runner, fixtures)

                def interrupted(*args, **kwargs):
                    linked()
                    raise RuntimeError('interrupted after linking')

                with patch.object(module, 'execute', side_effect=linked):
                    build()
                self.assertTrue((binary.parent / 'inputs.sha256').is_file())
                source.write_text('second inputs')
                with patch.object(module, 'execute', side_effect=interrupted), \
                        self.assertRaisesRegex(RuntimeError, 'interrupted after linking'):
                    build()
                self.assertEqual(binary.read_text(), 'second inputs')
                self.assertFalse((binary.parent / 'inputs.sha256').exists())
                source.write_text('first inputs')
                with patch.object(module, 'execute', side_effect=linked) as compile_command:
                    build()
                self.assertEqual(compile_command.call_count, 1)
                self.assertEqual(binary.read_text(), 'first inputs')

    def test_model_builds_keep_only_compiler_assignments_from_an_outer_make(self):
        flags = ' -j2 --jobserver-auth=fifo:/tmp/outer -- JOBS=8 CONFIG=soc.toml CXXFLAGS=-O2\\ -g'
        for runner in self.RUNNERS:
            with self.subTest(runner=runner), contextlib.ExitStack() as fixtures, \
                    patch.dict(os.environ, MAKEFLAGS=flags, MFLAGS='-j2'):
                os.environ.pop('OPT_FAST', None)
                _, _, module, build, linked = self.runner_fixture(runner, fixtures)
                with patch.object(module, 'execute', side_effect=linked) as compile_command:
                    build()
                environment = compile_command.call_args.kwargs['env']
                if runner != 'shared':
                    self.assertIn('OPT_FAST=-O1', compile_command.call_args.args[0])
                # --build-jobs (JOBS) alone sets the model's make job count.
                self.assertEqual(environment['MAKEFLAGS'], '-- CXXFLAGS=-O2\\ -g')
                self.assertNotIn('MFLAGS', environment)
                self.assertEqual(environment['PRISM_VERIFY_ROOT'], os.environ['PRISM_VERIFY_ROOT'])

    def test_model_builds_use_an_installed_compiler_cache(self):
        with patch.dict(os.environ), patch.object(artifacts.shutil, 'which', return_value='/usr/bin/ccache') as which:
            for name in ('OBJCACHE', 'CCACHE_SLOPPINESS', 'CCACHE_PCH_EXTSUM'):
                os.environ.pop(name, None)
            environment = artifacts.verilator_environment()
            self.assertTrue(os.access(environment['OBJCACHE'], os.X_OK))
            self.assertEqual(environment['CCACHE_PCH_EXTSUM'], '1')
            self.assertIn('include_file_mtime', environment['CCACHE_SLOPPINESS'])
            os.environ['OBJCACHE'] = ''
            environment = artifacts.verilator_environment()
            self.assertEqual(environment['OBJCACHE'], '')
            self.assertNotIn('CCACHE_SLOPPINESS', environment)
            del os.environ['OBJCACHE']
            which.return_value = None
            self.assertNotIn('OBJCACHE', artifacts.verilator_environment())

    def test_a_precompiled_header_is_identified_by_its_command_and_content(self):
        wrapper = Path(artifacts.__file__).with_name('objcache.sh')
        header = self.root / 'model__pch.h'
        output = self.root / 'model__pch.h.fast.gch'
        records = []
        for text, option in (('#define A 1', '-Os'), ('#define A 1', '-Os'), ('#define A 2', '-Os'),
                             ('#define A 2', '-O0')):
            header.write_text(text + '\n')
            subprocess.run([wrapper, 'g++', option, '-MMD', '-x', 'c++-header', header.name, '-o', output.name],
                           cwd=self.root, check=True)
            self.assertGreater(output.stat().st_size, 1000)
            records.append(Path(f'{output}.sum').read_text())
        self.assertEqual(records[0], records[1])
        self.assertEqual(len(set(records)), 3)

    def test_failure_detection_is_independent_of_pipe_chunk_boundaries(self):
        for chunks, failure in (
                ([b'FA', b'I', b'L case\n'], True),
                ([b'# Er', b'ro', b'r: case\n'], True),
                ([b'case FA', b'IL', b'ED'], True),
                ([b'byte count: FAIL', b'URE_COUNT=0\n'], False),
                ([b'pre' + b'ERROR:' + b'.' * 58, b'PASS\n'], False),
                ([b'PASS\n', b'FAIL'], True)):
            with self.subTest(chunks=chunks):
                parts = iter(chunks)
                pipe = SimpleNamespace(read=lambda count: next(parts, b''), close=lambda: None)
                tail = artifacts.TailLog(pipe, self.root / 'run.log')
                tail.finish()
                self.assertEqual(tail.error_seen, failure)
                self.assertEqual(tail.path.read_bytes(), b''.join(chunks))

    def model_fixture(self):
        """A model directory whose fake build reads the bench and an include found by search path."""
        directory = self.root / 'models/fixture'
        directory.mkdir(parents=True)
        bench = self.root / 'fixture_tb.sv'
        bench.write_text('module fixture_tb; `include "searched.svh" endmodule\n')
        searched = self.root / 'include/searched.svh'
        searched.parent.mkdir()
        searched.write_text('// first')

        def build(command, log, **options):
            (directory / 'simulate').write_text('binary')
            (directory / 'Vfixture_tb__ver.d').write_text(f'{directory}/Vfixture_tb.cpp : {bench} {searched}\n')
        return directory, bench, searched, build

    def test_model_reuse_tracks_every_file_the_build_read_and_ignores_the_job_count(self):
        directory, bench, searched, build = self.model_fixture()

        def command(jobs):
            return ['verilator', '--binary', '--build-jobs', str(jobs), '-I' + str(searched.parent),
                    '--Mdir', directory]

        with patch.object(artifacts, 'execute', side_effect=build) as compile_command:
            self.assertTrue(artifacts.compile_model(command(2), self.root / 'compile.log'))
            self.assertFalse(artifacts.compile_model(command(16), self.root / 'compile.log'))
            self.assertEqual(compile_command.call_count, 1)
            # Only the dependency list names the include.
            searched.write_text('// second')
            self.assertTrue(artifacts.compile_model(command(16), self.root / 'compile.log'))
            self.assertEqual(compile_command.call_count, 2)
            (directory / 'Vfixture_tb__ver.d').unlink()
            self.assertTrue(artifacts.compile_model(command(16), self.root / 'compile.log'))
            self.assertEqual(compile_command.call_count, 3)
        self.assertEqual(artifacts.model_directory(self.root, 'fixture_tb', command(2)[:-2]),
                         artifacts.model_directory(self.root, 'fixture_tb', command(16)[:-2]))
        self.assertNotEqual(artifacts.model_directory(self.root, 'fixture_tb', command(2)[:-2]),
                            artifacts.model_directory(self.root, 'fixture_tb', [*command(2)[:-2], '-GLAT=2']))

    def test_ci_restores_only_a_complete_model_with_current_dependencies(self):
        directory, bench, searched, build = self.model_fixture()
        command = ['verilator', '--binary', '--Mdir', directory]
        log = directory / 'compile.log'
        cache = self.root / 'compiled'

        def compile_bench(*args, **options):
            build(*args, **options)
            (directory / 'simulate').chmod(0o755)
            log.write_text('compiler diagnostics')

        with patch.dict(os.environ, PRISM_CI_MODELS=str(cache)), \
                patch.object(artifacts, 'execute', side_effect=compile_bench):
            self.assertTrue(artifacts.compile_model(command, log))
            (directory / 'test.log').write_text('case result')
            shutil.rmtree(directory)
            self.assertFalse(artifacts.compile_model(command, log))
            self.assertEqual(log.read_text(), 'compiler diagnostics')
            self.assertTrue(os.access(directory / 'simulate', os.X_OK))
            self.assertFalse((directory / 'test.log').exists())
            shutil.rmtree(directory)
            searched.write_text('// changed')
            self.assertTrue(artifacts.compile_model(command, log))
            shutil.rmtree(directory)
            archive, = cache.glob('*.zip')
            archive.write_bytes(b'broken')
            self.assertTrue(artifacts.compile_model(command, log))

    def test_a_name_added_to_a_search_directory_rebuilds_and_run_outputs_do_not(self):
        directory, bench, searched, build = self.model_fixture()
        first, library = self.root / 'first', self.root / 'library'
        first.mkdir()
        library.mkdir()
        command = ['verilator', '--binary', '-I' + str(first), '+incdir+' + str(searched.parent),
                   '-y', str(library), '--Mdir', directory]
        with patch.object(artifacts, 'execute', side_effect=build) as compile_command:
            self.assertTrue(artifacts.compile_model(command, self.root / 'compile.log'))
            # A case's logs and dumps in a search directory leave the model current.
            (first / 'simulate.log').write_text('run output')
            (first / 'rtl.hex').write_text('00000000')
            self.assertFalse(artifacts.compile_model(command, self.root / 'compile.log'))
            searched.write_text('// edited')
            self.assertTrue(artifacts.compile_model(command, self.root / 'compile.log'))
            # The build read include/searched.svh; a file of that name in an earlier
            # directory, or a module in a library directory, can take its place.
            for added in (first / searched.name, library / 'fixture_child.sv', searched.parent / 'other.vh'):
                added.write_text('// added')
                with self.subTest(added=added):
                    self.assertTrue(artifacts.compile_model(command, self.root / 'compile.log'))
                    self.assertFalse(artifacts.compile_model(command, self.root / 'compile.log'))
        self.assertEqual(compile_command.call_count, 5)

    def test_earlier_nested_include_invalidates_local_and_archived_models(self):
        for restore in (False, True):
            with self.subTest(restore=restore):
                root = self.root / ('archive' if restore else 'local')
                first = root / 'first'
                second = root / 'second'
                for base in (first, second):
                    (base / 'ports').mkdir(parents=True)
                name = 'ports/request.svh'
                bench = root / 'fixture_tb.sv'
                bench.write_text(f'`include "{name}"\n')
                (second / name).write_text('from second')
                directory = root / 'model'
                command = ['verilator', '--binary', '-I' + str(first), '+incdir+' + str(second),
                           '--Mdir', directory]
                log = root / 'compile.log'

                def build(command, log, **options):
                    selected = next(base / name for base in (first, second) if (base / name).is_file())
                    (directory / 'simulate').write_bytes(selected.read_bytes())
                    (directory / 'Vfixture_tb__ver.d').write_text(f'output : {bench} {selected}\n')
                    log.write_text('compiler diagnostics')

                with patch.dict(os.environ, PRISM_CI_MODELS=str(root / 'cache') if restore else ''), \
                        patch.object(artifacts, 'execute', side_effect=build):
                    self.assertTrue(artifacts.compile_model(command, log))
                    (first / 'ports/unrelated.svh').write_text('other model')
                    self.assertFalse(artifacts.compile_model(command, log))
                    if restore:
                        shutil.rmtree(directory)
                    (first / name).write_text('from first')
                    self.assertTrue(artifacts.compile_model(command, log))
                    self.assertEqual((directory / 'simulate').read_text(), 'from first')
                    self.assertFalse(artifacts.compile_model(command, log))

    def same_size_replacement(self, path):
        """Rewrite path in place with other bytes of the same length and restore its mtime."""
        before = path.stat()
        text = path.read_text()
        replacement = text[::-1] if text[::-1] != text else text.upper()
        self.assertEqual(len(replacement), len(text))
        self.assertNotEqual(replacement, text)
        path.write_text(replacement)
        os.utime(path, ns=(before.st_atime_ns, before.st_mtime_ns))
        # A ctime equal to the earlier one needs both writes in one timestamp tick; repeat until it moves.
        while path.stat().st_ctime_ns == before.st_ctime_ns:
            time.sleep(.001)
            os.utime(path, ns=(before.st_atime_ns, before.st_mtime_ns))
        after = path.stat()
        self.assertEqual((after.st_size, after.st_mtime_ns, after.st_ino),
                         (before.st_size, before.st_mtime_ns, before.st_ino))

    def test_a_same_size_replacement_with_its_mtime_restored_rebuilds_in_one_process(self):
        directory, bench, searched, build = self.model_fixture()
        command = ['verilator', '--binary', '--Mdir', directory]
        with patch.object(artifacts, 'execute', side_effect=build) as compile_command:
            self.assertTrue(artifacts.compile_model(command, self.root / 'compile.log'))
            self.assertFalse(artifacts.compile_model(command, self.root / 'compile.log'))
            self.same_size_replacement(searched)
            self.assertTrue(artifacts.compile_model(command, self.root / 'compile.log'))
        self.assertEqual(compile_command.call_count, 2)

    def test_a_file_replaced_during_the_build_leaves_the_model_unpublished(self):
        directory, bench, searched, build = self.model_fixture()

        def replaced_while_building(command, log, **options):
            build(command, log)
            self.same_size_replacement(searched)

        command = ['verilator', '--binary', '--Mdir', directory]
        with patch.object(artifacts, 'execute', side_effect=replaced_while_building):
            self.assertTrue(artifacts.compile_model(command, self.root / 'compile.log'))
        self.assertFalse((directory / 'inputs.sha256').exists())
        self.assertFalse((directory / 'build.stamp').exists())
        with patch.object(artifacts, 'execute', side_effect=build) as compile_command:
            self.assertTrue(artifacts.compile_model(command, self.root / 'compile.log'))
            self.assertFalse(artifacts.compile_model(command, self.root / 'compile.log'))
        self.assertEqual(compile_command.call_count, 1)

    def test_a_file_edited_while_its_digest_is_taken_leaves_the_model_unpublished(self):
        directory, bench, searched, build = self.model_fixture()
        file_digest = artifacts._file_digest
        edited = []

        def edited_while_hashing(path, *key):
            if path == str(searched) and not edited:
                edited.append(path)
                searched.write_text('// edited after the stat')
            return file_digest(path, *key)

        command = ['verilator', '--binary', '--Mdir', directory]
        with patch.object(artifacts, 'execute', side_effect=build), \
                patch.object(artifacts, '_file_digest', side_effect=edited_while_hashing):
            self.assertTrue(artifacts.compile_model(command, self.root / 'compile.log'))
        self.assertEqual(edited, [str(searched)])
        self.assertFalse((directory / 'inputs.sha256').exists())

    def test_a_symbolic_link_retargeted_during_the_build_leaves_the_model_unpublished(self):
        directory, bench, searched, build = self.model_fixture()
        other = searched.with_name('other.svh')
        other.write_text('// other')
        link = searched.with_name('linked.svh')
        link.symlink_to(searched.name)

        def retargeted_while_building(command, log, **options):
            (directory / 'simulate').write_text('binary')
            (directory / 'Vfixture_tb__ver.d').write_text(f'{directory}/Vfixture_tb.cpp : {bench} {link}\n')
            replacement = link.with_name('linked.tmp')
            replacement.symlink_to(other.name)
            os.replace(replacement, link)

        command = ['verilator', '--binary', '--Mdir', directory]
        with patch.object(artifacts, 'execute', side_effect=retargeted_while_building):
            self.assertTrue(artifacts.compile_model(command, self.root / 'compile.log'))
        self.assertFalse((directory / 'inputs.sha256').exists())

    def test_relative_dependencies_resolve_from_the_build_directory(self):
        directory, bench, searched, build = self.model_fixture()
        (directory / 'Vfixture_tb__ver.d').write_text(
            f'Vfixture_tb.cpp : {bench.relative_to(self.root)} {searched.relative_to(self.root)}\n')
        self.assertIsNone(artifacts.dependency_digest(directory))
        # execute runs the build from ROOT.
        with patch.object(artifacts, 'ROOT', self.root):
            self.assertIsNotNone(artifacts.dependency_digest(directory))

    def test_compiler_flag_variables_change_the_tool_identity(self):
        with patch.dict(os.environ):
            for key in ('USER_CPPFLAGS', 'USER_LDFLAGS', 'USER_LDLIBS', 'MAKEFLAGS', 'OPT_FAST', 'OPT_SLOW',
                        'OPT', 'M32', 'VERILATOR_BIN'):
                os.environ.pop(key, None)
            identities = {artifacts.tool_identity()}
            for key, value in (('USER_CPPFLAGS', '-O0'), ('USER_LDFLAGS', '-Wl,--as-needed'),
                               ('USER_LDLIBS', '-lm'), ('OPT_FAST', '-O1'), ('OPT_SLOW', '-Os'),
                               ('OPT', '-g'), ('M32', '-m32'), ('VERILATOR_BIN', 'verilator_bin_dbg')):
                os.environ[key] = value
                identities.add(artifacts.tool_identity())
            for assignment in ('USER_CPPFLAGS=-O2', 'USER_LDFLAGS=-Wl,--no-as-needed', 'USER_LDLIBS=-lz'):
                os.environ['MAKEFLAGS'] = ' -- ' + assignment
                identities.add(artifacts.tool_identity())
            self.assertEqual(len(identities), 12)
            # Make's other flags and assignments leave it unchanged.
            os.environ['MAKEFLAGS'] = ' -j4 --jobserver-auth=3,4 -- USER_LDLIBS=-lz PROGRAM=a.S'
            self.assertIn(artifacts.tool_identity(), identities)

    def test_a_rebuild_with_kept_intermediates_starts_without_the_earlier_build_output(self):
        program = '''import os
from pathlib import Path
import sys
model = Path(sys.argv[-1])
(model / 'present.txt').write_text('\\n'.join(sorted(p.name for p in model.iterdir())))
(model / 'Vtop.mk').write_text('makefile')
(model / 'Vtop__ALL.o').write_text(os.environ.get('CXXFLAGS', 'default flags'))
(model / 'Vtop__ver.d').write_text(f'{model}/Vtop.cpp : {sys.argv[1]}')
(model / 'simulate').write_text('linked binary')
(model / 'simulate').chmod(0o755)
'''
        bench = self.root / 'top.sv'
        bench.write_text('module top; endmodule\n')
        with patch.dict(os.environ, PRISM_VERIFY_KEEP_MODELS='1'), artifacts.session() as budget:
            model = budget.bind(self.root / 'results/model', generated=True)
            command = [sys.executable, '-c', program, bench, '--binary', '-o', 'simulate', '--Mdir', model]
            self.assertTrue(artifacts.compile_model(command, model / 'compile.log'))
            self.assertFalse(artifacts.compile_model(command, model / 'compile.log'))
            with patch.dict(os.environ, CXXFLAGS='-O0'):
                self.assertTrue(artifacts.compile_model(command, model / 'compile.log'))
            present = (model / 'present.txt').read_text().split()
            self.assertEqual((model / 'Vtop__ALL.o').read_text(), '-O0')
        self.assertFalse({'Vtop.mk', 'Vtop__ALL.o', 'Vtop__ver.d', 'simulate'} & set(present))
        # Logs, the store's marker and the caller's other files stay.
        self.assertTrue({'.binding.json', 'compile.log', 'present.txt'} <= set(present))

    def test_job_count_defaults_to_the_available_cpus_and_rejects_other_values(self):
        with patch.dict(os.environ):
            os.environ.pop('JOBS', None)
            self.assertEqual(artifacts.verilator_jobs(), len(os.sched_getaffinity(0)))
            os.environ['JOBS'] = '3'
            self.assertEqual(artifacts.verilator_jobs(), 3)
            for value in ('0', '-1', 'two', ''):
                os.environ['JOBS'] = value
                with self.subTest(value=value), self.assertRaisesRegex(ValueError, 'JOBS must be a positive'):
                    artifacts.verilator_jobs()

    def test_store_keeps_many_small_entries_and_names_the_file_limit(self):
        with artifacts.session() as budget:
            for index in range(40):
                budget.bind(self.root / 'results' / str(index) / 'model', generated=True)
            budget.check()
            self.assertEqual(len(list((budget.root / 'outputs').iterdir())), 40)
            with patch.object(artifacts, 'FILE_COUNT_LIMIT', 50), \
                    self.assertRaisesRegex(artifacts.BudgetExceeded, '50-file store limit'):
                budget.check()


if __name__ == '__main__':
    unittest.main()
