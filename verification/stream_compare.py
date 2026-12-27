"""Compare RTL and Spike retirement records and trap entries in execution order.

Called by the program and benchmark runners with producer commands containing
{trace} FIFO placeholders. Writes stream.json and failure history; rejects bad
records, unequal events/lengths, a missing final halt record, failed exits and
deadlines.
Producers must write zeroes for absent effects. The caller checks final RAM.
With several harts each row starts with a hart column, rows follow RTL
retirement order, and order and halt are per hart."""
from collections import deque
import hashlib
from itertools import repeat
import json
from operator import lt
import os
from pathlib import Path
import selectors
import struct
import subprocess
import time

from scripts.build.artifacts import TailLog, store, terminate

# The RTL serializers and Spike use this format for retirements and trap
# entries. The valid bit gates publication.
FIELDS = ('order', 'pc', 'instruction', 'pc_after', 'rd_write', 'rd', 'rd_value',
          'memory_completed', 'memory_address', 'read_mask', 'write_mask',
          'read_value', 'write_value', 'trap', 'cause', 'halt')
HISTORY = 128  # recent matches kept for failure diagnostics
QUEUE_RECORDS = 128  # unmatched parsed records allowed per producer
MAX_LINE = 1024  # byte ceiling for one record, including a partial read
WIDTHS = (64, 32, 32, 32, 1, 5, 32, 1, 32, 4, 4, 32, 32, 1, 32, 1)
TRAP = FIELDS.index('trap')
HART_WIDTH = 32


def compare_streams(rtl_command, reference_command, work, *, timeout=180,
                    max_instructions=5000000, region=None, harts=1, observer=None):
    """Compare contiguous retirement order through bounded FIFO queues.

    Commands use {trace} as the FIFO placeholder. Backpressure bounds the faster
    producer. A reference requesting --rtl-stdin receives each parsed RTL row
    before it has a matching reference row. The limit applies to the total of
    retirement records and trap entries. harts > 1 selects rows with a leading
    hart column; every hart must publish a halt record, and region counts
    hart 0. observer(hart, record) receives each matched record, in FIELDS
    order, and raises RuntimeError to fail the comparison."""
    work = Path(work)
    shared = harts > 1
    columns = ('hart',) + FIELDS if shared else FIELDS
    widths = (HART_WIDTH,) + WIDTHS if shared else WIDTHS
    limits = tuple(1 << bits for bits in widths)
    pack = struct.Struct(f'<{len(columns)}Q').pack  # digest bytes of one row
    first = len(columns) - len(FIELDS)  # index of order in a row
    work.mkdir(parents=True, exist_ok=True)
    budget = store()
    history = deque(maxlen=HISTORY)
    states = {}
    selector = selectors.DefaultSelector()
    count = 0
    trap_count = 0
    hart_records = [0] * harts
    hart_traps = [0] * harts
    halted = set()
    started = False
    finished = False
    measured = 0
    digest = hashlib.sha256()
    error = None
    mismatching = None
    forward = '--rtl-stdin' in reference_command
    pending_input = bytearray()
    spike_input = None
    input_registered = False

    def close_input():
        nonlocal spike_input, input_registered
        if input_registered:
            selector.unregister(spike_input)
            input_registered = False
        if spike_input is not None:
            spike_input.close()
            spike_input = None
        pending_input.clear()

    def parse(name, s):
        # Leave complete lines in the byte buffer when the comparison queue fills.
        buffer = s['buffer']
        queue = s['queue']
        other = states['spike' if name == 'rtl' else 'rtl']['queue']
        start = 0
        while len(queue) < QUEUE_RECORDS:
            end = buffer.find(b'\n', start)
            if end < 0:
                break
            line = buffer[start:end]
            start = end + 1
            if len(line) > MAX_LINE:
                raise RuntimeError(f'{name}: oversized retirement record')
            if not s['header']:
                if tuple(line.decode('ascii').strip().split(',')) != columns:
                    raise RuntimeError(f'{name}: invalid retirement header')
                s['header'] = True
                continue
            # Equal text has equal fields, so the row that the other producer
            # already queued at this position needs no second parse.
            twin = other[len(queue)] if len(queue) < len(other) else None
            if twin is not None and twin[0] == line:
                values = twin[1]
            else:
                parts = line.decode('ascii').strip().split(',')
                if len(parts) != len(columns):
                    raise RuntimeError(f'{name}: invalid retirement field count')
                try:
                    values = tuple(map(int, parts, repeat(16)))
                except ValueError:
                    raise RuntimeError(f'{name}: invalid hexadecimal retirement field') from None
                if min(values) < 0 or not all(map(lt, values, limits)):
                    raise RuntimeError(f'{name}: retirement field out of range')
            hart = values[0] if shared else 0
            if hart >= harts:
                raise RuntimeError(f'{name}: retirement record names hart {hart} of {harts}')
            if values[first] != s['orders'].get(hart, 0):
                raise RuntimeError(f'{name}: retirement order discontinuity' + (f' on hart {hart}' if shared else ''))
            s['orders'][hart] = values[first] + 1
            s['rows'] += 1
            if s['rows'] > max_instructions:
                raise RuntimeError(f'{name}: instruction limit exceeded')
            queue.append((line, values))
            if name == 'rtl' and spike_input is not None:
                pending_input.extend(line + b'\n')
        s['peak_queue'] = max(s['peak_queue'], len(queue))
        del buffer[:start]
        if b'\n' not in buffer and len(buffer) > MAX_LINE:
            raise RuntimeError(f'{name}: oversized unfinished record')
    try:
        for name, command in (('rtl', rtl_command), ('spike', reference_command)):
            fifo = work / (name + '.fifo')
            fifo.unlink(missing_ok=True)
            os.mkfifo(fifo, 0o600)
            # Open the read end before launching the writer without waiting for it.
            fd = os.open(fifo, os.O_RDONLY | os.O_NONBLOCK)
            state = {'fifo': fifo, 'fd': fd, 'queue': deque(), 'buffer': bytearray(),
                     'header': False, 'eof': False, 'rows': 0, 'orders': {}, 'registered': True, 'peak_queue': 0, 'peak_buffer': 0}
            states[name] = state
            selector.register(fd, selectors.EVENT_READ, name)
            pipe_input = name == 'spike' and forward
            process = subprocess.Popen([str(a).replace('{trace}', str(fifo)) for a in command],
                cwd=work, stdin=subprocess.PIPE if pipe_input else subprocess.DEVNULL, stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT, start_new_session=True)
            state['process'] = process
            state['log'] = TailLog(process.stdout, work / (name + '.log'))
            if pipe_input:
                spike_input = process.stdin
                os.set_blocking(spike_input.fileno(), False)
        deadline = time.monotonic() + timeout
        while True:
            budget.check(interval=.1)
            if time.monotonic() > deadline:
                raise RuntimeError(f'Stream comparison timed out after {timeout}s')
            for name, s in states.items():
                parse(name, s)
                rc = s['process'].poll()
                if rc is not None and rc != 0:
                    raise RuntimeError(f'{name} exited with status {rc}; see {name}.log')
                # Let the FIFO apply backpressure when the producer gets ahead.
                want = not s['eof'] and len(s['queue']) < QUEUE_RECORDS
                if want and not s['registered']:
                    selector.register(s['fd'], selectors.EVENT_READ, name)
                    s['registered'] = True
                if not want and s['registered']:
                    selector.unregister(s['fd'])
                    s['registered'] = False
            # Every unforwarded row still occupies the RTL comparison queue.
            # Its capacity bounds pending input even if Spike stalls.
            if spike_input is not None:
                if pending_input and not input_registered:
                    selector.register(spike_input, selectors.EVENT_WRITE, 'rtl_input')
                    input_registered = True
                elif not pending_input and input_registered:
                    selector.unregister(spike_input)
                    input_registered = False
                if states['rtl']['eof'] and not pending_input:
                    close_input()
            # Poll immediately when a pair is ready. Otherwise wait at most
            # 50 ms before checking deadlines and producer exits again.
            ready_pairs = all(s['queue'] for s in states.values())
            for key, _ in selector.select(0 if ready_pairs else .05):
                name = key.data
                if name == 'rtl_input':
                    try:
                        sent = os.write(key.fd, pending_input)
                        del pending_input[:sent]
                    except BlockingIOError:
                        pass
                    except BrokenPipeError:
                        close_input()
                    continue
                s = states[name]
                data = os.read(s['fd'], 4096)
                if data:
                    s['buffer'].extend(data)
                    s['peak_buffer'] = max(s['peak_buffer'], len(s['buffer']))
                    parse(name, s)
                elif s['process'].poll() is not None:
                    if s['process'].returncode != 0:
                        raise RuntimeError(f'{name} exited with status {s["process"].returncode}; see {name}.log')
                    if s['buffer']:
                        raise RuntimeError(f'{name}: truncated final retirement record')
                    if not s['header']:
                        raise RuntimeError(f'{name}: missing retirement header')
                    s['eof'] = True
                else:
                    # A FIFO is readable at EOF before its writer has opened.
                    time.sleep(.001)

            a, b = states['rtl'], states['spike']
            # Pair by contiguous architectural order, never by simulation cycle
            # or PC alone (loops legitimately revisit the same PC many times).
            while a['queue'] and b['queue']:
                actual = a['queue'].popleft()[1]
                expected = b['queue'].popleft()[1]
                hart = expected[0] if shared else 0
                record = expected[first:]
                if actual != expected:
                    mismatching = {'rtl': dict(zip(columns, actual)), 'spike': dict(zip(columns, expected))}
                    differences = [f'{k}: RTL=0x{x:x}, Spike=0x{y:x}' for k, x, y in zip(columns, actual, expected) if x != y]
                    event = 'trap record' if actual[first + TRAP] or record[TRAP] else 'instruction'
                    where = f'hart {hart}, ' if shared else ''
                    raise RuntimeError(f'{event} {count} ({where}Spike PC 0x{record[1]:08x}): ' + '; '.join(differences))
                if hart in halted:
                    raise RuntimeError('Retirement after the final halt record' + (f' of hart {hart}' if shared else ''))
                if record[-1]:
                    halted.add(hart)
                # Match the harness boundary convention: include the first
                # start-PC retirement, but exclude the first end-PC retirement.
                if region and hart == 0 and not record[TRAP]:
                    started |= record[1] == region[0]
                    if started and not finished:
                        if record[1] == region[1]:
                            finished = True
                        else:
                            measured += 1
                history.append(expected)
                digest.update(pack(*expected))
                count += 1
                trap_count += record[TRAP]
                hart_records[hart] += 1
                hart_traps[hart] += record[TRAP]
                if observer is not None:
                    observer(hart, record)

            if a['eof'] and not a['queue'] and b['queue']:
                raise RuntimeError('RTL retirement stream ended before Spike')
            if b['eof'] and not b['queue'] and a['queue']:
                raise RuntimeError('Spike retirement stream ended before RTL')
            if a['eof'] and b['eof']:
                if a['queue'] or b['queue']:
                    raise RuntimeError('Unequal retirement stream lengths')
                if len(halted) != harts:
                    raise RuntimeError('Reference did not publish the final halt record' +
                                       (f' of every hart; halted: {sorted(halted)}' if shared else ''))
                if region and not finished:
                    raise RuntimeError('Reference did not complete measurement region')
                break
    except (OSError, RuntimeError, UnicodeError, ValueError) as exc:
        error = str(exc)
    finally:
        close_input()
        for s in states.values():
            if 'process' in s:
                terminate(s['process'])
        for name, s in states.items():
            try:
                if 'log' in s:
                    s['log'].finish()
                    if s['log'].error_seen and error is None:
                        error = 'Producer reported a failure; see rtl.log/spike.log'
                    if name == 'spike' and error and error.startswith('spike exited with status'):
                        for message in s['log'].path.read_text(errors='replace').splitlines():
                            if message.startswith('Spike reference: '):
                                error += f' ({message})'
                                break
            except RuntimeError as exc:
                if error is None:
                    error = str(exc)
            finally:
                os.close(s['fd'])
                s['fifo'].unlink(missing_ok=True)
        selector.close()

    # Preserve the stream identity on success and the bounded history on failure.
    result = {'passed': error is None, 'matched_records': count, 'matched_instructions': count - trap_count,
            'region_instructions': measured,
            'retirement_sha256': digest.hexdigest(), 'history_capacity': HISTORY,
            'queue_capacity_records': QUEUE_RECORDS, 'error': error,
            'peak_queue_records': {k: s['peak_queue'] for k, s in states.items()},
            'peak_buffer_bytes': {k: s['peak_buffer'] for k, s in states.items()}}
    if shared:
        result['matched_records_per_hart'] = hart_records
        result['matched_instructions_per_hart'] = [
            records - traps for records, traps in zip(hart_records, hart_traps)
        ]
    (work / 'stream.json').write_text(json.dumps(result, indent=2) + '\n')
    failure = work / 'failure.json'
    if error:
        failure.write_text(json.dumps({**result, 'recent_matches': [dict(zip(columns, row)) for row in history], 'mismatch': mismatching}, indent=2) + '\n')
        raise RuntimeError(error)
    failure.unlink(missing_ok=True)
    return result
