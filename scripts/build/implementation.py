"""Synthesis reuse and the GOAL and EFFORT choices of the FPGA toolchains.

A strategy table chooses the tool settings behind each GOAL and EFFORT value;
this module validates that table and runs it. scripts/vivado/strategies.toml,
the default, lists Vivado commands; a toolchain such as Placebo names its own
table, whose strategies are option lists (see table()).

Synthesis runs once per set of inputs. A synthesis directory's
synthesis.json records the key of the netlist it holds, and a caller that asks
for the same key reuses that netlist (post_synth.dcp for Vivado) instead of
running the tool again.

Implementation runs the strategies of one EFFORT level in order, each in its
own tool process under attempts/<strategy>/, so a tool failure in one
attempt leaves the others. It stops at the first attempt that passes: timing
met, the tool exited successfully, the routed artifact (post_route.dcp for
Vivado) written and, when the caller exports a product such as a bitstream
from it, that export succeeded.
Otherwise it keeps the completed attempt with the best slack; an attempt whose
tool failed is never kept. The implementation directory links to the kept
attempt's files (copies them if linking fails), and effort.json records every
attempt and the one kept.

A completed attempt's attempt.json records the fingerprint of everything it
depends on (the caller's input files and settings, its strategy and its argv)
and hashes of the files that decide its outcome. A later run at any EFFORT
reuses an attempt whose fingerprint and files match. Non-winning attempts
keep their reports and recorded outcomes but discard their checkpoints. If
one must be selected or exported, its route runs again. An attempt whose tool
failed keeps no record and runs again, because that failure can come from the
host rather than the inputs.
"""
from contextlib import contextmanager
import fcntl
import gzip
import hashlib
import json
import math
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tomllib

ROOT = Path(__file__).resolve().parents[2]
TABLE = ROOT / 'scripts/vivado/strategies.toml'
GOALS = ('fmax', 'area')
EFFORTS = ('low', 'medium', 'high', 'max')
DEFAULT_GOAL = 'fmax'
DEFAULT_EFFORT = 'high'
# Inputs of scripts/vivado/synthesize.tcl besides the design sources and
# manifests; layout.py gives it the source list.
SYNTHESIS_SCRIPTS = (*(ROOT / 'scripts/vivado' / name for name in (
    'synthesize.tcl', 'synthesis_reports.tcl', 'mmio_cdc.tcl', 'interrupt_cdc.tcl', 'soc_reset.tcl',
    'cache_request_boundary.tcl')), ROOT / 'scripts/build/layout.py')
# Prefix of the SoC cache-boundary audit's error, which follows post_synth.dcp;
# the failing path categories follow it on the same line.
AUDIT_FAILURE = 'Structural audit failed: '
# Words that reach Tcl unquoted: command names, options and directive names.
WORD = re.compile(r'^-?[A-Za-z][A-Za-z0-9_]*$')
# Words of an option-list strategy: options and their values, passed as argv.
OPTION = re.compile(r'^(--?[a-z][a-z0-9-]*|[A-Za-z0-9_.]+)$')
# Timing criteria: which worst slacks an attempt must keep non-negative, setup first.
# 'setup' serves a toolchain whose routed analysis estimates setup slack only.
CRITERIA = {'internal': ('internal_setup', 'internal_hold'), 'all': ('setup', 'hold'), 'setup': ('setup',)}
# The routed checkpoint every implementation attempt writes beside timing.json.
ROUTED = 'post_route.dcp'
# Written only by a timing assertion that found the routed design missing
# timing, before the script's error guard exits with status ASSERTED.
MISSED = 'timing_miss.txt'
ASSERTED = 1
# Files an attempt writes that a reader takes for the selected route. A run
# removes them from the implementation directory before it starts, whether or
# not an attempt directory still names them.
SELECTED = (ROUTED, 'post_place.dcp', 'timing.json', MISSED, 'summary.txt', 'timing_summary.rpt',
            'setup_paths.rpt', 'hold_paths.rpt', 'route_status.rpt', 'utilization.rpt', 'drc.rpt', 'effort.json',
            'internal_setup_paths.rpt', 'internal_hold_paths.rpt', 'internal_summary.txt', 'check_timing.rpt',
            'clocks.rpt', 'setup_by_edge.csv', 'clock_timing_post_route.csv', 'clock_timing_post_route.txt')


def options_table(data):
    """Whether a loaded table uses the option-list schema: every strategy is a list."""
    strategies = data.get('strategy', {})
    return bool(strategies) and all(isinstance(strategy, list) for strategy in strategies.values())


def _words(value, pattern):
    return isinstance(value, list) and all(isinstance(word, str) and pattern.match(word) for word in value)


def table(path=None):
    """Return the validated strategy table at PATH, by default TABLE.

    The Vivado schema gives every GOAL a [goal.NAME] synth_design word list and
    each [strategy.NAME] place and route command lists. The option-list schema
    gives [goal] NAME = options for the goals the tool offers, [strategy]
    NAME = options, and netlist = the strategies tried at every EFFORT when
    the design is a synthesized netlist (default: default). Both list [effort].
    """
    path = Path(TABLE if path is None else path)
    data = tomllib.loads(path.read_text())
    goals = data.get('goal', {})
    strategies = data.get('strategy', {})
    efforts = data.get('effort', {})
    if options_table(data):
        if not goals or not set(goals) <= set(GOALS) or not all(_words(value, OPTION) for value in goals.values()):
            raise ValueError(f'{path}: [goal] must map goals among {", ".join(GOALS)} to option lists')
        for name, options in strategies.items():
            if not _words(options, OPTION):
                raise ValueError(f'{path}: strategy.{name} must be a list of option words')
        netlist = data.setdefault('netlist', ['default'])
        if not isinstance(netlist, list) or not netlist or any(name not in strategies or strategies[name]
                                                                 for name in netlist):
            raise ValueError(f'{path}: netlist must list known strategies that pass no options')
    else:
        for goal in GOALS:
            if not _words(goals.get(goal, {}).get('synth_design'), WORD):
                raise ValueError(f'{path}: goal.{goal}.synth_design must be a list of option words')
        for name, strategy in strategies.items():
            for stage in ('place', 'route'):
                commands = strategy.get(stage)
                if not isinstance(commands, list) or not commands or not all(
                        command and _words(command, WORD) for command in commands):
                    raise ValueError(f'{path}: strategy.{name}.{stage} must list commands of option words')
    for level in EFFORTS:
        names = efforts.get(level)
        if not isinstance(names, list) or not names:
            raise ValueError(f'{path}: effort.{level} must list at least one strategy')
        unknown = [name for name in names if name not in strategies]
        if unknown:
            raise ValueError(f'{path}: effort.{level} names unknown strategies ' + ', '.join(unknown))
    return data


def synth_options(goal, path=None):
    """Synthesis options for GOAL, as separate words; a goal the table omits raises ValueError."""
    data = table(path)
    if not options_table(data):
        return list(data['goal'][goal]['synth_design'])
    if goal not in data['goal']:
        raise ValueError(f'GOAL={goal} is unavailable with this toolchain; its strategy table offers ' +
                         ', '.join(data['goal']))
    return list(data['goal'][goal])


def strategy_file(name, path=None):
    """(file name, text) of the strategy file that one attempt's command reads.

    A Vivado strategy is Tcl that the attempt script sources; an option-list
    strategy is JSON {"strategy": NAME, "options": [...]}.
    """
    data = table(path)
    if options_table(data):
        return 'strategy.json', json.dumps({'strategy': name, 'options': data['strategy'][name]}) + '\n'
    return 'strategy.tcl', strategy_tcl(name, path)


def strategy_tcl(name, path=None):
    """Tcl that sets prism_place_steps and prism_route_steps for one strategy."""
    strategy = table(path)['strategy'][name]
    lines = [f'# Strategy {name} from {Path(TABLE if path is None else path).relative_to(ROOT)}']
    for stage in ('place', 'route'):
        commands = ' '.join('{' + ' '.join(command) + '}' for command in strategy[stage])
        lines.append(f'set prism_{stage}_steps {{{commands}}}')
    lines.append(f'set prism_strategy {name}')
    return '\n'.join(lines) + '\n'


def vivado_identity(vivado):
    """Executable path, size, time and version text; a reused netlist needs the same Vivado."""
    found = shutil.which(vivado) or (vivado if Path(vivado).is_file() else None)
    if found is None:
        return {'command': vivado, 'available': False}
    executable = Path(found).resolve()
    try:
        version = subprocess.run([str(executable), '-version'], capture_output=True, text=True,
                                 check=True).stdout
    except (OSError, subprocess.CalledProcessError) as error:
        version = f'unavailable: {error}'
    status = executable.stat()
    return {'executable': str(executable), 'bytes': status.st_size, 'mtime_ns': status.st_mtime_ns,
            'version': version.strip()}


@contextmanager
def directory_lock(directory):
    """Hold the lock that make actions take on DIRECTORY, so two runs never share it."""
    directory.parent.mkdir(parents=True, exist_ok=True)
    with (directory.parent / f'.{directory.name}.lock').open('w') as handle:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise ValueError(f'Another action is using {directory}; wait for it') from None
        yield


def digest(paths, settings):
    """Key of a build step: its settings plus every input file's path and content."""
    value = hashlib.sha256(json.dumps(settings, sort_keys=True, default=str).encode())
    for path in sorted(set(map(Path, paths))):
        value.update(str(path).encode())
        with path.open('rb') as stream:
            hashlib.file_digest(stream, lambda: value)
    return value.hexdigest()


def file_digest(path):
    """Hash one artifact without loading an entire checkpoint into memory."""
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def compress_file(source):
    """Gzip SOURCE to SOURCE.gz atomically and remove the uncompressed file."""
    source = Path(source)
    target = source.with_name(source.name + '.gz')
    staged = source.with_name(source.name + '.gz.tmp')
    try:
        with source.open('rb') as raw, gzip.open(staged, 'wb', compresslevel=6) as compressed:
            shutil.copyfileobj(raw, compressed)
        staged.replace(target)
        source.unlink()
    finally:
        staged.unlink(missing_ok=True)
    return target


def publish(source, destination):
    """Publish an immutable artifact, copying when a hardlink is unavailable."""
    destination.unlink(missing_ok=True)
    try:
        os.link(source, destination)
    except OSError:
        shutil.copy2(source, destination)


def export_routed(attempt, routed, image):
    """Publish a toolchain's routed bitstream as the image to program."""
    try:
        publish(Path(attempt['directory']) / routed, image)
        return True
    except OSError:
        image.unlink(missing_ok=True)
        return False


def run_logged(command, cwd, log, *, echo=False, record=None, env=None, check=False):
    """Run a tool with its combined output in LOG, echoed when ECHO; return (returncode, text).

    record, when given, is a run.json command list that receives the argv.
    With check=True a nonzero exit raises RuntimeError naming the log.
    """
    command = [str(part) for part in command]
    if record is not None:
        record.append({'argv': command, 'cwd': str(cwd)})
    print('Running:', ' '.join(command), flush=True)
    environment = dict(os.environ if env is None else env)
    with open(log, 'w') as handle:
        handle.write('$ ' + ' '.join(command) + '\n')
        handle.flush()
        process = subprocess.Popen(command, cwd=cwd, env=environment, stdout=subprocess.PIPE,
                                   stderr=subprocess.STDOUT, text=True, errors='replace')
        for line in process.stdout:
            handle.write(line)
            if echo:
                sys.stdout.write(line)
        returncode = process.wait()
    if echo:
        sys.stdout.flush()
    if check and returncode:
        raise RuntimeError(f"{Path(command[0]).name} failed ({returncode}); see {log}")
    return returncode, Path(log).read_text(errors='replace')


def synthesize(directory, command, key, *, run, checkpoint='post_synth.dcp'):
    """Run COMMAND in DIRECTORY unless its synthesis.json holds KEY; return the synthesis record.

    run(command, cwd, log) returns (returncode, output text). CHECKPOINT names
    the netlist file that COMMAND writes in DIRECTORY. A failed
    cache-boundary audit that left a checkpoint is returned in
    record['audit_failure'] as its failing categories; any other failure
    raises RuntimeError.
    """
    directory.mkdir(parents=True, exist_ok=True)
    record_path = directory / 'synthesis.json'
    checkpoint = directory / checkpoint
    if record_path.is_file():
        record = json.loads(record_path.read_text())
        if record.get('key') == key and checkpoint.is_file():
            print(f'Reusing synthesis in {directory}', flush=True)
            return {**record, 'reused': True}
    record_path.unlink(missing_ok=True)
    checkpoint.unlink(missing_ok=True)
    log = directory / 'run.log'
    returncode, text = run(command, directory, log)
    audit_failure = None
    if returncode:
        audit = re.search(rf'^Synthesis failed: {re.escape(AUDIT_FAILURE)}(.+)$', text, re.MULTILINE)
        if audit and checkpoint.is_file():
            audit_failure = f'{audit.group(1)} (see {directory / "cache_boundary"})'
        else:
            raise RuntimeError(f'Synthesis failed; see {log}')
    elif not checkpoint.is_file():
        raise RuntimeError(f'Synthesis did not produce {checkpoint}; see {log}')
    record = {'key': key, 'checkpoint': str(checkpoint), 'audit_failure': audit_failure}
    record_path.write_text(json.dumps(record, indent=2) + '\n')
    return {**record, 'reused': False}


def soc_synthesis(layout, hierarchy, directory, *, part, architecture, cpu_mhz, threads, goal, run, generics=(),
                  vivado='vivado'):
    """Synthesize one hierarchy of the SoC that CONFIG selects into DIRECTORY, or reuse it.

    ARCHITECTURE supplies the memory primitives. The key covers the design
    sources and manifests, the architecture's files, the synthesis scripts, the
    FPGA part, analysis clock, hierarchy, GOAL options, top-level generics,
    THREADS and the Vivado installation.
    """
    options = synth_options(goal)
    sources = layout.synthesis_sources(hierarchy, architecture=architecture)
    command = [vivado, '-mode', 'batch', '-notrace', '-log', 'vivado.log', '-journal', 'vivado.jou',
               '-source', ROOT / 'scripts/vivado/synthesize.tcl', '-tclargs', part, cpu_mhz, threads,
               directory, hierarchy, architecture.path or '-', *options, *generics]
    # The component's general inventory can omit units declared only by the entry point.
    key = digest([*sources, *layout.files, *layout.manifests, *architecture.inputs(), *SYNTHESIS_SCRIPTS],
                 {'hierarchy': hierarchy, 'part': part, 'cpu_mhz': cpu_mhz, 'options': options,
                  'generics': list(generics), 'threads': threads, 'tool': vivado_identity(vivado)})
    return synthesize(directory, command, key, run=run)


def met(timing, criterion):
    if timing is None:
        return False
    return all(timing.get(name) is not None and timing[name] >= 0 for name in CRITERIA[criterion])


def score(timing, criterion):
    """Order attempts that miss timing: non-negative hold first, then the larger setup slack."""
    setup_name, *hold_names = CRITERIA[criterion]
    setup = timing.get(setup_name)
    hold = all(timing.get(name) is not None and timing[name] >= 0 for name in hold_names)
    return (hold, setup if setup is not None else float('-inf'))


def classify(attempt, criterion, routed=ROUTED):
    """Set an attempt record's met and status from its timing, return code and files.

    passed: timing met, the tool exited 0 and the run produced ROUTED.
    misses timing: routed, with slack that misses CRITERION, and an exit of 0
    or the timing assertion's exit: status ASSERTED, MISSED written and a
    negative slack.
    tool failed: no routed result or usable timing.json, or any other
    nonzero exit, such as a signal after MISSED or an error after timing.json.
    A validated pruned record establishes that the run produced a checkpoint;
    the caller must restore it before publishing or exporting that route.
    """
    target = Path(attempt['directory'])
    timing = attempt['timing']
    attempt['met'] = met(timing, criterion)
    routed = timing is not None and ((target / routed).is_file() or attempt.get('pruned', False))
    negative = routed and any(timing[name] is not None and timing[name] < 0 for name in CRITERIA[criterion])
    # The timing assertion writes MISSED only after finding both worst paths.
    complete = timing is not None and all(timing[name] is not None for name in CRITERIA[criterion])
    asserted = attempt['returncode'] == ASSERTED and complete and negative and (target / MISSED).is_file()
    if not routed or not (attempt['returncode'] == 0 or asserted):
        attempt['status'] = 'tool failed'
    elif attempt['met']:
        attempt['status'] = 'passed'
    else:
        attempt['status'] = 'misses timing'
    return attempt


def outcome(attempt, routed=ROUTED):
    """The words that follow 'Strategy <name>: ' for an attempt."""
    if attempt['status'] == 'passed':
        return 'meets timing'
    if attempt['status'] == 'export failed':
        return 'meets timing, but its export failed'
    if attempt['status'] == 'misses timing':
        return 'misses timing'
    if attempt['timing'] is None:
        return 'no timing result'
    if not (Path(attempt['directory']) / routed).is_file():
        return f'no {routed}'
    return f'tool failed after timing analysis (exit {attempt["returncode"]})'


def attempt_result(target, strategy, returncode, criterion, *, pruned=False, routed=ROUTED):
    """The classified record of the attempt in TARGET, with the slack its timing.json reports."""
    try:
        timing = json.loads((target / 'timing.json').read_text())
    except (OSError, ValueError):
        timing = None
    # Each slack CRITERION reads is a finite number, or null where no path exists.
    def usable(value):
        return value is None or (type(value) in (int, float) and math.isfinite(value))

    if not isinstance(timing, dict) or not all(name in timing and usable(timing[name]) for name in CRITERIA[criterion]):
        timing = None
    attempt = {'strategy': strategy, 'directory': str(target), 'returncode': returncode, 'timing': timing}
    if pruned:
        attempt['pruned'] = True
    return classify(attempt, criterion, routed)


def outcome_files(target, routed=ROUTED):
    """sha256 of each file in TARGET that decides an attempt's status."""
    return {name: file_digest(target / name)
            for name in (routed, 'timing.json', MISSED) if (target / name).is_file()}


def recorded(target, fingerprint=None, routed=ROUTED):
    """Return TARGET's record if its files and requested fingerprint match."""
    try:
        record = json.loads((target / 'attempt.json').read_text())
        if (fingerprint is None or record['fingerprint'] == fingerprint) and \
                isinstance(record['fingerprint'], str) and type(record['returncode']) is int and \
                record['outputs'] == outcome_files(target, routed) and type(record.get('pruned', False)) is bool and \
                (not record.get('pruned') or (routed not in record['outputs'] and 'timing.json' in record['outputs'])):
            return record
    except (OSError, ValueError, KeyError, TypeError):
        pass
    return None


def write_attempt_record(target, record):
    """Publish the record whole or not at all."""
    staged = target / 'attempt.json.tmp'
    staged.write_text(json.dumps(record) + '\n')
    staged.replace(target / 'attempt.json')


def prune_checkpoints(target, status, routed=ROUTED):
    """Discard checkpoints while preserving a matching completed attempt's outcome."""
    if (target / routed).is_file():
        record = recorded(target, routed=routed)
        (target / routed).unlink()
        if record is not None:
            # Validate before deletion, so pruning cannot certify changed results.
            record['outputs'].pop(routed)
            record['pruned'] = True
            record['export_failed'] = status == 'export failed'
            write_attempt_record(target, record)
    (target / 'post_place.dcp').unlink(missing_ok=True)
    for scratch in ('qdb', 'dni'):
        shutil.rmtree(target / scratch, ignore_errors=True)


def implement(directory, effort, criterion, command, *, run, inputs, settings, export=None,
              strategies=None, routed=ROUTED, names=None):
    """Run EFFORT's strategies into DIRECTORY, reusing unchanged attempts; return the kept attempt.

    STRATEGIES is the strategy table, by default TABLE; NAMES, when given,
    replaces its EFFORT list. command(attempt_directory, strategy_file)
    returns the tool argv of one attempt without writing files; the attempt
    writes ROUTED and timing.json beside its reports. run(command, cwd, log) returns
    (returncode, output text). CRITERION names the slacks an attempt must keep
    non-negative: 'internal' for register-to-register paths, 'all' for every
    constrained path or 'setup' for setup slack alone. INPUTS and SETTINGS are the files and values an attempt
    depends on that its argv and strategy do not show: the synthesis key, the
    checkpoint it opens, the scripts it sources and the tool identity.
    export(attempt), when given, returns whether an attempt that meets timing
    wrote its product. A failed export advances to the next strategy. If the
    run still needs an image, retry strategies with pruned export failures.
    Raises RuntimeError when no attempt completes.
    """
    names = table(strategies)['effort'][effort] if names is None else names
    key = digest(inputs, settings)
    directory.mkdir(parents=True, exist_ok=True)
    # Withdraw published files before any attempt writes to their linked inodes,
    # so a failed run leaves none looking selected. The caller's own files stay.
    published = {path.name for path in directory.glob('attempts/*/*') if path.is_file()}
    for name in published | set(SELECTED) | {routed}:
        (directory / name).unlink(missing_ok=True)

    def run_attempt(name, *, reuse=True):
        target = directory / 'attempts' / name
        filename, strategy = strategy_file(name, strategies)
        strategy_path = target / filename
        argv = [str(part) for part in command(target, strategy_path)]
        fingerprint = digest([], {'inputs': key, 'argv': argv, 'strategy': strategy})
        record = recorded(target, fingerprint, routed) if reuse else None
        attempt = None if record is None else attempt_result(
            target, name, record['returncode'], criterion, pruned=record.get('pruned', False), routed=routed)
        if attempt is not None and attempt.get('pruned') and attempt['status'] == 'passed':
            if export is not None and record.get('export_failed') is True:
                attempt['status'] = 'export failed'
            else:
                # A passing route needs its checkpoint for selection or export.
                attempt = None
        if attempt is not None and attempt['status'] != 'tool failed':
            print(f'Reusing strategy {name} in {target}', flush=True)
            attempt['reused'] = True
        else:
            # An attempt runs in an emptied directory, so none of its files
            # come from an earlier run.
            target.mkdir(parents=True, exist_ok=True)
            for path in target.iterdir():
                if path.is_file():
                    path.unlink()
            strategy_path.write_text(strategy)
            returncode, _ = run(argv, target, target / 'run.log')
            attempt = attempt_result(target, name, returncode, criterion, routed=routed)
            attempt['reused'] = False
            if attempt['status'] != 'tool failed':
                write_attempt_record(target, {'fingerprint': fingerprint, 'returncode': returncode,
                                              'outputs': outcome_files(target, routed)})
        if attempt['status'] == 'passed' and export is not None and not export(attempt):
            attempt['status'] = 'export failed'
        print(f'Strategy {name}: {outcome(attempt, routed)}', flush=True)
        return attempt

    attempts = []
    for name in names:
        attempt = run_attempt(name)
        attempts.append(attempt)
        if attempt['status'] == 'passed':
            break
    else:
        # An export can fail transiently, independently of routing and timing.
        for index, attempt in enumerate(attempts):
            if attempt.get('pruned') and attempt['status'] == 'export failed':
                attempts[index] = run_attempt(attempt['strategy'], reuse=False)
                if attempts[index]['status'] == 'passed':
                    break
    while True:
        completed = [attempt for attempt in attempts if attempt['status'] != 'tool failed']
        if not completed:
            raise RuntimeError('Implementation failed in every attempt; see ' +
                               ', '.join(str(Path(attempt['directory']) / 'run.log') for attempt in attempts))
        kept = next((attempt for attempt in completed if attempt['status'] == 'passed'), None) or \
            max(completed, key=lambda attempt: score(attempt['timing'], criterion))
        if not kept.get('pruned'):
            break
        # Restore a pruned winner and rank its fresh result against the other attempts.
        attempts[attempts.index(kept)] = run_attempt(kept['strategy'], reuse=False)
    statuses = {attempt['strategy']: attempt['status'] for attempt in attempts}
    for target in (directory / 'attempts').iterdir():
        if target.is_dir() and target.name != kept['strategy']:
            prune_checkpoints(target, statuses.get(target.name), routed)
    for path in Path(kept['directory']).iterdir():
        if path.is_file():
            publish(path, directory / path.name)
    record = {'effort': effort, 'criterion': criterion, 'kept': kept['strategy'], 'attempts': attempts}
    (directory / 'effort.json').write_text(json.dumps(record, indent=2) + '\n')
    return kept
