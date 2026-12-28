"""Exercise live producers, backpressure, failure handling and bounded storage.

Run: PYTHONPATH=.:verification python3 -m unittest tests.test_stream_compare"""
import json
import os
from pathlib import Path
import subprocess
import signal
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

from tests.soc_inputs import fixture_path
from scripts.build import artifacts
from scripts.build.artifacts import ArtifactStore, BudgetExceeded, LOG_LIMIT, ROOT, execute, session, size, reset_case, tool_identity
from stream_compare import compare_streams, QUEUE_RECORDS

# Synthetic retirement rows use the NOP encoding and a fabricated x1
# value to isolate field comparison. Most modes change one field, truncate
# the stream, fail the process or test an I/O limit.
PRODUCER = r'''
import os,sys,time,subprocess
path,mode,total,delay,*flags=sys.argv[1:]
total=int(total);delay=float(delay)
if mode=='hang': time.sleep(10)
with open(path,'w',buffering=1) as f:
 f.write('order,pc,instruction,pc_after,rd_write,rd,rd_value,memory_completed,memory_address,read_mask,write_mask,read_value,write_value,trap,cause,halt\n')
 if mode=='noheader': f.write('bad\n');sys.exit(0)
 if mode=='oversize': f.write('a'*10000+'\n');sys.exit(0)
 for i in range(total):
  values=[i,i*4,19,i*4+4,1,1,i,0,0,0,0,0,0,0,0,int(i==total-1)]
  if mode in ('trap','wrong_cause') and i==3:
   values=[i,i*4,0x73,0x100,0,0,0,0,0,0,0,0,0,1,11 if mode=='trap' else 3,0]
  if mode=='mismatch' and i==3: values[6]+=1
  if mode=='order' and i==3: values[0]+=1
  if mode=='nohalt': values[-1]=0
  if mode=='trailing': values[-1]=int(i==total-2)
  if mode=='short' and i==total-1: break
  line=','.join(format(v,'x') for v in values)
  if flags and sys.stdin.readline() != line+'\n': sys.exit(8)
  if mode=='partial' and i==total-1: f.write(line);break
  f.write(line+'\n')
  if i==3 and mode in ('mismatch','linger'): time.sleep(10)
  if delay: time.sleep(delay)
 if mode=='flood':
  for _ in range(512): os.write(1,b'x'*8192)
if mode=='error': sys.exit(7)
if mode=='reported': print('FAIL: an assertion failed without a nonzero exit status')
'''

# Two-hart rows alternate harts with per-hart order and end with each hart's
# halt. Modes drop hart 1's halt, break hart 1's order or change one value.
HART_PRODUCER = r'''
import sys
path,mode,total=sys.argv[1:]
total=int(total)
with open(path,'w') as f:
 f.write('hart,order,pc,instruction,pc_after,rd_write,rd,rd_value,memory_completed,memory_address,read_mask,write_mask,read_value,write_value,trap,cause,halt\n')
 for i in range(total):
  hart,order=i%2,i//2
  halt=int(order==total//2-1 and not (mode=='nohalt1' and hart==1))
  if mode=='order' and hart==1 and order==2: order=5
  values=[hart,order,order*4,19,order*4+4,1,1,order+(mode=='mismatch' and i==5),0,0,0,0,0,0,0,0,halt]
  if mode=='trap0' and hart==0 and order==2:
   values=[hart,order,order*4,0x73,0x100,0,0,0,0,0,0,0,0,0,1,11,0]
  f.write(','.join(format(v,'x') for v in values)+'\n')
'''


class StreamTests(unittest.TestCase):
    """Check bounded stream comparison and process/artifact cleanup with synthetic producers."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.env = patch.dict(os.environ, {'PRISM_VERIFY_ROOT': str(self.root / 'artifacts'),
                                       'PRISM_VERIFY_BUDGET_MIB': '16'})
        self.env.start()

    def tearDown(self):
        self.env.stop()
        self.temp.cleanup()

    def command(self, mode='normal', total=100, delay=0):
        return [sys.executable, '-u', '-c', PRODUCER, '{trace}', mode, str(total), str(delay)]

    def compare(self, a='normal', b='normal', total=100, **kwargs):
        return compare_streams(self.command(a, total), self.command(b, total), self.root / 'artifacts/tmp/case',
                               timeout=kwargs.pop('timeout', 5), **kwargs)

    def test_long_stream_and_bounded_backpressure(self):
        result = compare_streams(self.command(total=5000), self.command(total=5000, delay=.0001),
                               self.root / 'artifacts/tmp/case', timeout=10)
        self.assertEqual(result['matched_instructions'], 5000)
        self.assertTrue(all(n <= QUEUE_RECORDS for n in result['peak_queue_records'].values()))
        # 5120 = one 4096-byte read on top of at most a MAX_LINE (1024-byte) partial record.
        self.assertTrue(all(n <= 5120 for n in result['peak_buffer_bytes'].values()))
        self.assertLess(size(self.root), 1024 * 1024)
        self.assertFalse(list(self.root.rglob('*.csv')))
        self.assertFalse(list(self.root.rglob('*.fifo')))

    def test_region_is_counted_from_reference(self):
        """Count start-PC through the event before end-PC, independently of producer timing."""
        self.assertEqual(self.compare(total=8, region=(4, 16))['region_instructions'], 3)

    def test_spike_can_wait_for_each_rtl_row_before_publishing(self):
        # The reference emits a row only after reading its RTL input. A trap
        # counts as a matching record but contributes no region instruction.
        result = compare_streams(self.command('trap', 500), [*self.command('trap', 500), '--rtl-stdin'],
                                 self.root / 'artifacts/tmp/case', timeout=5, region=(4, 16))
        self.assertEqual(result['matched_records'], 500)
        self.assertEqual(result['matched_instructions'], 499)
        self.assertEqual(result['region_instructions'], 2)

    def test_detects_wrong_trap_cause(self):
        with self.assertRaisesRegex(RuntimeError, r'trap record 3 .*cause: RTL=0xb, Spike=0x3'):
            self.compare('trap', 'wrong_cause')

    def test_first_mismatch_stops_both_producers(self):
        # Both producers pause after record 3 so neither can finish on its own before the check.
        producers = []
        popen = subprocess.Popen

        def start(*args, **kwargs):
            process = popen(*args, **kwargs)
            self.addCleanup(process.wait)
            self.addCleanup(process.kill)
            producers.append(process)
            return process

        began = time.monotonic()
        with patch('stream_compare.subprocess.Popen', side_effect=start), \
                self.assertRaisesRegex(RuntimeError, 'instruction 3'):
            self.compare('mismatch', 'linger', total=50)
        self.assertLess(time.monotonic() - began, 3)
        failure = json.loads((self.root / 'artifacts/tmp/case/failure.json').read_text())
        self.assertEqual(failure['matched_instructions'], 3)
        self.assertEqual(len(failure['recent_matches']), 3)
        self.assertEqual(len(producers), 2)
        for process in producers:
            self.assertIsNotNone(process.poll(), f'Producer {process.pid} is still running')

    def test_history_does_not_grow_with_run_length(self):
        with self.assertRaisesRegex(RuntimeError, 'Reference did not publish the final halt record'):
            self.compare('nohalt', 'nohalt', total=2000)
        failure = json.loads((self.root / 'artifacts/tmp/case/failure.json').read_text())
        self.assertEqual(len(failure['recent_matches']), 128)
        self.assertLess((self.root / 'artifacts/tmp/case/failure.json').stat().st_size, 100000)

    def test_bad_streams_and_unequal_lengths(self):
        for mode, message in [('order', 'order discontinuity'), ('oversize', 'oversized'),
                             ('partial', 'truncated'), ('short', 'ended before'),
                             ('trailing', 'Retirement after the final halt record'), ('error', 'status 7')]:
            with self.subTest(mode=mode), self.assertRaisesRegex(RuntimeError, message):
                self.compare(mode, 'trailing' if mode == 'trailing' else 'normal')

    def test_harts_keep_their_own_order_and_halt(self):
        def command(mode='normal'):
            return [sys.executable, '-c', HART_PRODUCER, '{trace}', mode, '20']
        seen = []
        result = compare_streams(command(), command(), self.root / 'artifacts/tmp/case', timeout=5, harts=2,
                                 observer=lambda hart, record: seen.append((hart, record[0])),
                                 region=(4, 12))
        self.assertEqual(result['matched_records'], 20)
        self.assertEqual(result['matched_records_per_hart'], [10, 10])
        self.assertEqual(result['matched_instructions_per_hart'], [10, 10])
        self.assertEqual(result['region_instructions'], 2)  # hart 0's PCs 4 and 8
        self.assertEqual(seen[:4], [(0, 0), (1, 0), (0, 1), (1, 1)])
        trapped = compare_streams(command('trap0'), command('trap0'), self.root / 'artifacts/tmp/case',
                                  timeout=5, harts=2)
        self.assertEqual(trapped['matched_records_per_hart'], [10, 10])
        self.assertEqual(trapped['matched_instructions_per_hart'], [9, 10])
        for mode, message in [('nohalt1', r'final halt record of every hart; halted: \[0\]'),
                              ('order', 'order discontinuity on hart 1'),
                              ('mismatch', r'instruction 5 \(hart 1, Spike PC 0x00000008\): rd_value')]:
            with self.subTest(mode=mode), self.assertRaisesRegex(RuntimeError, message):
                reference = command(mode if mode == 'nohalt1' else 'normal')
                compare_streams(command(mode), reference, self.root / 'artifacts/tmp/case', timeout=5, harts=2)
        with self.assertRaisesRegex(RuntimeError, 'invalid retirement header'):
            compare_streams(self.command(total=4), self.command(total=4), self.root / 'artifacts/tmp/case',
                            timeout=5, harts=2)

    def test_timeout_before_fifo_open(self):
        began = time.monotonic()
        with self.assertRaisesRegex(RuntimeError, 'timed out'):
            self.compare('hang', timeout=.2)
        self.assertLess(time.monotonic() - began, 3)

    def test_instruction_limit(self):
        with self.assertRaisesRegex(RuntimeError, 'instruction limit'):
            self.compare(max_instructions=5)

    def test_successful_stream_does_not_hide_producer_failure(self):
        for _ in range(8):
            with self.assertRaisesRegex(RuntimeError, 'status 7'):
                self.compare('error', 'error', total=1)
        with self.assertRaisesRegex(RuntimeError, 'reported a failure'):
            self.compare('reported')

    def test_logs_are_bounded_while_they_are_drained(self):
        self.compare('flood', 'flood')
        self.assertEqual((self.root / 'artifacts/tmp/case/rtl.log').stat().st_size, LOG_LIMIT)

    def test_slow_budget_scan_backs_off_periodic_checks(self):
        budget = ArtifactStore()
        now = 100.0

        def scan():
            nonlocal now
            now += 1

        with patch('scripts.build.artifacts.time.monotonic', side_effect=lambda: now), \
                patch.object(budget, '_check', side_effect=scan) as check:
            budget.check(interval=.1)
            budget.check(interval=.1)
            check.assert_called_once()

            budget.check()
            self.assertEqual(check.call_count, 2)
            now += 5
            budget.check(interval=.1)
            self.assertEqual(check.call_count, 3)

    def test_periodic_checks_share_a_timer_only_within_one_store(self):
        with patch('scripts.build.artifacts.time.monotonic', return_value=100.), \
                patch.object(ArtifactStore, '_check') as check:
            artifacts.store().check(interval=.1)
            artifacts.store().check(interval=.1)
            check.assert_called_once()
            with patch.dict(os.environ, PRISM_VERIFY_ROOT=str(self.root / 'other')):
                artifacts.store().check(interval=.1)
            self.assertEqual(check.call_count, 2)
            artifacts.store().check()
            self.assertEqual(check.call_count, 3)

    def test_session_rejects_command_growth_between_periodic_checks(self):
        returned = False
        with patch('scripts.build.artifacts.time.monotonic', return_value=100.):
            with self.assertRaisesRegex(BudgetExceeded, 'disk budget'):
                with session() as budget:
                    work = budget.cache('active')
                    budget.check()
                    execute([sys.executable, '-c', 'open("large", "wb").write(bytes(20 * 1024 * 1024))'],
                            work / 'command.log', cwd=work)
                    returned = True
        self.assertTrue(returned)
        self.assertFalse(work.exists())

    def test_retention_across_many_sessions(self):
        # Every session shares one artifact root. Fresh output names must not let
        # completed runs accumulate past the 16 MiB budget set in setUp.
        root = ArtifactStore().root
        for i in range(40):
            with session():
                p = root / 'outputs' / str(i)
                p.mkdir()
                (p / 'blob').write_bytes(b'x' * 1024 * 1024)
                ArtifactStore().check()
            self.assertLessEqual(size(root), 16 * 1024 * 1024)

    def assert_exits(self, pid):
        """Wait for a killed process to exit. Its pipes close before its state changes."""
        deadline = time.monotonic() + 5
        while True:
            try:
                state = Path(f'/proc/{pid}/stat').read_text().rsplit(')', 1)[1].split()[0]
            except (FileNotFoundError, ProcessLookupError):
                return
            if state == 'Z':
                return
            if time.monotonic() > deadline:
                self.fail(f'Process {pid} is still in state {state}')
            time.sleep(.01)

    def test_command_timeout_reaps_grandchildren(self):
        root = ArtifactStore().root
        pidfile = self.root / 'grandchild.pid'
        code = 'import subprocess,time; from pathlib import Path; p=subprocess.Popen(["sleep","30"]); Path(' + repr(str(pidfile)) + ').write_text(str(p.pid)); time.sleep(30)'
        with session(), self.assertRaises(subprocess.TimeoutExpired):
            execute([sys.executable, '-c', code], root / 'timeout.log', timeout=.2)
        pid = int(pidfile.read_text())
        self.assert_exits(pid)

    def test_active_job_is_stopped_and_oversized_output_removed(self):
        root = ArtifactStore().root
        with self.assertRaisesRegex(BudgetExceeded, 'disk budget'):
            with session() as budget:
                work = root / 'outputs/oversized'
                budget.bind(work)
                execute([sys.executable, '-c',
                    'from pathlib import Path; import time; Path(' + repr(str(work / 'large')) +
                    ').write_bytes(b"x"*(20*1024*1024)); time.sleep(30)'], work / 'test.log', timeout=3)
        self.assertLessEqual(size(root), 16 * 1024 * 1024)
        self.assertFalse((root / 'outputs/oversized').exists())

    def test_interrupting_waiter_does_not_clean_the_lock_owner(self):
        root = ArtifactStore().root
        env = dict(os.environ, PYTHONPATH=str(ROOT))
        code = 'from scripts.build.artifacts import session; from pathlib import Path; import time\nwith session():\n Path(' + repr(str(root / 'tmp/owner')) + ').write_text("active")\n time.sleep(20)'
        owner = subprocess.Popen([sys.executable, '-c', code], env=env, start_new_session=True,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        waiter = None
        try:
            deadline = time.monotonic() + 5
            while not (root / 'tmp/owner').exists():
                if time.monotonic() > deadline:
                    self.fail('Owner failed to acquire lock')
                time.sleep(.01)
            identity = (root / 'session.json').read_text()
            waiter = subprocess.Popen([sys.executable, '-c', code], env=env, start_new_session=True,
                                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            time.sleep(.1)
            waiter.send_signal(signal.SIGINT)
            waiter.wait(timeout=3)
            self.assertNotEqual(waiter.returncode, 0)
            self.assertEqual((root / 'session.json').read_text(), identity)
            self.assertTrue((root / 'tmp/owner').exists())
            self.assertIsNone(owner.poll())
        finally:
            from scripts.build.artifacts import terminate
            terminate(waiter)
            terminate(owner)

    def test_output_cannot_consume_the_store_or_source_tree(self):
        budget = ArtifactStore()
        with self.assertRaises(ValueError):
            budget.bind(budget.root)
        with self.assertRaises(ValueError):
            budget.bind(ROOT / 'source')

    def test_new_attempt_invalidates_previous_success_and_metrics(self):
        work = self.root / 'case'
        work.mkdir()
        (work / 'stream.json').write_text('{"passed":true,"memory_checked":true}')
        (work / 'metrics.json').write_text('{"retired_instructions":1}')
        (work / 'program.bin').write_bytes(b'program')
        (work / 'spike-ram.bin').write_bytes(b'filled')
        reset_case(work)
        self.assertFalse((work / 'stream.json').exists())
        self.assertFalse((work / 'metrics.json').exists())
        self.assertFalse((work / 'spike-ram.bin').exists())
        self.assertTrue((work / 'program.bin').exists())

    def test_compiler_environment_invalidates_cached_identity(self):
        before = tool_identity()
        with patch.dict(os.environ, {'CXXFLAGS': '-DVERIFICATION_CACHE_TEST'}):
            self.assertNotEqual(tool_identity(), before)
        with patch.dict(os.environ, {'MAKEFLAGS': ' -- PROGRAM=first.asm CONFIG=base'}):
            first = tool_identity()
        with patch.dict(os.environ, {'MAKEFLAGS': ' -- PROGRAM=second.asm CONFIG=base'}):
            self.assertEqual(first, tool_identity())
        with patch.dict(os.environ, {'MAKEFLAGS': ' -- CXXFLAGS=-DCACHE_TEST'}):
            self.assertNotEqual(first, tool_identity())

    def test_prepare_failure_cannot_leave_a_stale_passing_comparison(self):
        from program_io import Layout, prepare_program
        work = self.root / 'bad-program'
        work.mkdir()
        source = self.root / 'bad.asm'
        source.write_text('invalid_instruction')
        (work / 'stream.json').write_text('{"passed":true,"memory_checked":true}')
        layout = Layout(fixture_path('scalar'), build_root=self.root / 'layout')
        with patch('program_io.execute', side_effect=RuntimeError('assembly failed')):
            with self.assertRaisesRegex(RuntimeError, 'assembly failed'):
                prepare_program(source, work, layout=layout)
        self.assertFalse((work / 'stream.json').exists())

    def test_interrupt_stops_producer_started_from_worker_thread(self):
        root = ArtifactStore().root
        pidfile = self.root / 'worker.pid'
        env = dict(os.environ, PYTHONPATH=str(ROOT))
        child = 'import os,time; from pathlib import Path; Path(' + repr(str(pidfile)) + ').write_text(str(os.getpid())); time.sleep(30)'
        code = 'from concurrent.futures import ThreadPoolExecutor; from scripts.build.artifacts import session,execute; import sys\nwith session():\n with ThreadPoolExecutor(1) as pool:\n  pool.submit(execute,[sys.executable,"-c",' + repr(child) + '],' + repr(str(root / 'worker.log')) + ').result()'
        parent = subprocess.Popen([sys.executable, '-c', code], env=env, start_new_session=True,
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            deadline = time.monotonic() + 5
            # write_text creates the file before it writes the pid.
            while not pidfile.exists() or not pidfile.read_text():
                if time.monotonic() > deadline:
                    self.fail('Worker failed to start')
                time.sleep(.01)
            pid = int(pidfile.read_text())
            parent.send_signal(signal.SIGINT)
            parent.wait(timeout=3)
            self.assertNotEqual(parent.returncode, 0)
            self.assert_exits(pid)
        finally:
            from scripts.build.artifacts import terminate
            terminate(parent)


if __name__ == '__main__':
    unittest.main()
