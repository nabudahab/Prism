"""Plan and run CI's integration simulations from tests/ci.toml, and its shards of a proof.

A case's covers tags name the parts it checks. The case runs on the first listed
SoC manifest where it applies, then on a later manifest only when that manifest
installs an implementation of a covered part the case has not run with. A
tile's implementation is its core RTL and caches, so a manifest that changes
only ISA extensions adds only the cases those extensions select. Each listed
system runs the system cases no earlier system selects. Planning fails when a
case runs nowhere or a listed manifest adds no run. The SoC manifests of an
upstream part are placed last, and only --upstream PART lists or runs their cases.

Run: PYTHONPATH=.:verification python3 tests/ci_plan.py list
     PYTHONPATH=.:verification python3 tests/ci_plan.py run --shard 1/3 --jobs 4
     PYTHONPATH=.:verification python3 tests/ci_plan.py run --upstream hazard3
     PYTHONPATH=.:verification python3 tests/ci_plan.py prove source/core_tiles/base/core.toml --shard 1/2
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
from functools import cache
import hashlib
import os
from pathlib import Path
import queue
import subprocess
import sys
import tempfile
import threading
import time
import tomllib

from scripts.build import proof, system_tests
from scripts.build.bench_bindings import covered_parts
from scripts.build.bench_cases import available, integration_benches
from scripts.build.layout import Layout
from scripts.build.system import load_system

ROOT = Path(__file__).resolve().parents[1]
CI = ROOT / 'tests/ci.toml'
VERIFICATION = Path(os.environ.get('PRISM_VERIFY_ROOT', ROOT / 'build/verification'))


def implementations(layout, tag):
    """Identify each part a covers tag names in a SoC; empty when the SoC installs none."""
    tiles, manifests = covered_parts(layout, tag)
    # An inherited core manifest lists its parent's files as absolute paths.
    return {str(path) for path in manifests} | {
        (tuple(sorted(str((Path(tile.core_path).parent / name).resolve()) for name in tile.core['files'])),
         tuple(sorted(str(path) for path, _, _ in tile.cache_components.values())))
        for tile in tiles}


def schedule(names, keys, identity):
    """Assign each key to its first applicable manifest and to each later one that adds a part.

    identity(name, key) returns the set of covered parts, or None when the key
    does not apply to that manifest. Returns the runs, the keys that run
    nowhere and the manifests that add no run."""
    runs = []
    seen = {}
    for name in names:
        for key in keys:
            # An empty set can still select a case for its first run.
            parts = identity(name, key)
            if parts is not None and (key not in seen or parts - seen[key]):
                seen.setdefault(key, set()).update(parts)
                runs.append((name, *key))
    used = {run[0] for run in runs}
    return runs, [key for key in keys if key not in seen], [name for name in names if name not in used]


def partition(runs, records, shard):
    """Place likely users of one model together, preserving plan order within each shard.

    Runtime arguments and program images can share a build. The simulator still
    decides reuse from the complete command and dependencies after preparing inputs.
    """
    first, count = shard
    if count == 1:
        return runs
    groups = {}
    timeouts = []
    for index, (manifest, bench, name) in enumerate(runs):
        case = records.get(manifest, {}).get((bench, name), {})
        timeouts.append(case.get('timeout', 0))
        parameters = tuple(sorted(case.get('parameters', {}).items()))
        key = manifest, bench, case.get('case', name), parameters
        groups.setdefault(key, []).append(index)

    # Distribute large groups first. Count work for this manifest twice
    # because it also lengthens the queue that must run on one worker.
    loads = [0] * count
    builds = [0] * count
    manifests = {}
    assignment = [None] * len(runs)
    budgets = {}
    singles = {}
    for key, indices in sorted(groups.items(), key=lambda item: -len(item[1])):
        same = manifests.setdefault(key[0], [0] * count)
        target = min(range(count), key=lambda i: (loads[i] + same[i], builds[i], same[i]))
        loads[target] += len(indices)
        builds[target] += 1
        same[target] += len(indices)
        budget = budgets.setdefault(key[0], [0] * count)
        for index in indices:
            assignment[index] = target
            budget[target] += timeouts[index]
        if len(indices) == 1:
            singles.setdefault(key[0], []).append(indices[0])

    # Explicit timeouts hint at long simulations. Moving a model can cost a
    # cache miss, so exchange single-case models only when the receiving queue
    # still has a smaller timeout sum after the move. Keep each manifest's
    # queue lengths and shared models intact.
    for manifest, indices in singles.items():
        budget = budgets[manifest]
        longest = max(indices, key=lambda i: timeouts[i])
        duration = timeouts[longest]
        if not duration:
            continue
        other = min(indices, key=lambda i: budget[assignment[i]])
        source = assignment[longest]
        target = assignment[other]
        if not timeouts[other] and budget[target] + duration < budget[source] - duration:
            assignment[longest], assignment[other] = target, source
    return [run for run, target in zip(runs, assignment) if target == first - 1]


def plan(upstream=None, shard=(1, 1)):
    """Return (manifest, bench, case) runs, or raise ValueError naming every coverage gap.

    The runs are those of the upstream part's SoCs, or without a part those of
    every manifest that belongs to none."""
    listed = tomllib.loads(CI.read_text())
    parts = {name: [(CI.parent / path).resolve() for path in part['socs']]
             for name, part in listed.get('upstream', {}).items()}
    pinned = [soc for part in parts.values() for soc in part]
    socs, systems = ([(CI.parent / name).resolve() for name in listed[key]] for key in ('socs', 'systems'))
    socs += pinned
    with tempfile.TemporaryDirectory(prefix='prism-ci-plan-') as directory:
        layouts = {}

        def layout(config):
            config = Path(config).resolve()
            if config not in layouts:
                layouts[config] = Layout(config, build_root=Path(directory) / str(len(layouts)))
            return layouts[config]

        benches = {soc: integration_benches(layout(soc)) for soc in socs}
        keys = dict.fromkeys((bench.top, case['name']) for suite in benches.values()
                             for bench in suite for case in bench.cases)
        records = {soc: {(bench.top, case['name']): case for bench in suite
                         for case in available(bench, layout(soc), honor_description=False)}
                   for soc, suite in benches.items()}

        @cache
        def covered(soc, tag):
            return implementations(layout(soc), tag)

        def soc_parts(soc, key):
            case = records[soc].get(key)
            if case is None:
                return None
            return {(tag, part) for tag in case.get('covers', []) for part in covered(soc, tag)}

        selected = {}
        for system in systems:
            _, spec, board, _ = load_system(system)
            selected[system] = system_tests.cases(spec, {soc.name: layout(soc.config) for soc in spec.socs}, board)
        # System applicability depends on its composition. Schedule each
        # applicable case once by returning an empty implementation set.
        results = (schedule(socs, keys, soc_parts),
                   schedule(systems, [(system_tests.TOP, case) for case in system_tests.CASES],
                            lambda system, key: set() if key[1] in selected[system] else None))
    problems = []
    for _, missing, unused in results:
        problems += [f'{bench} CASE={case} applies to no manifest in {CI.name}' for bench, case in missing]
        problems += [f'{name.relative_to(ROOT)} adds no run; remove it from {CI.name}' for name in unused]
    if problems:
        raise ValueError('\n'.join(problems))
    runs = [run for scheduled, _, _ in results for run in scheduled
            if (run[0] in parts[upstream] if upstream else run[0] not in pinned)]
    return [(manifest.relative_to(ROOT), bench, case)
            for manifest, bench, case in partition(runs, records, shard)]


def run(command, store=None):
    """Run one planned simulation. Return its output and whether it passed.

    store is a verification store for this command alone; runs that share one
    wait for each other. A runner that skips the planned case names its bench.
    CI provides every tool such a case needs, so that SKIP fails the run even
    though make sim exits 0. A bench's own SKIP lines name workloads its SoC
    cannot host."""
    runner_skip = 'SKIP ' + command[3].removeprefix('BENCH=') + ' '
    environment = {**os.environ, **({'PRISM_VERIFY_ROOT': str(store)} if store else {})}
    # Simulation is single-threaded, so concurrent runs share the CPUs for model builds.
    shared = [f'JOBS={max(2, os.cpu_count() // 4)}'] if store else []
    started = time.monotonic()
    process = subprocess.Popen([*command, *shared], cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                               env=environment)
    lines = list(process.stdout)
    passed = process.wait() == 0 and not any(line.startswith(runner_skip) for line in lines)
    return f'{time.monotonic() - started:.0f} s\n' + ''.join(lines), passed


def run_all(commands, jobs):
    """Run the commands, jobs at a time, and return the failed ones in plan order.

    Commands for one manifest share its build directory and models, so they
    run one after another. Parallel runs use a store per worker, or per manifest
    in CI so paths embedded in models stay independent of worker order."""
    queues = {}
    for command in commands:
        queues.setdefault(command[2], []).append(command)
    failed = []
    printing = threading.Lock()
    stores = queue.SimpleQueue()
    for index in range(jobs):
        stores.put(VERIFICATION.with_name(f'{VERIFICATION.name}-{index}') if jobs > 1 else None)

    def run_queue(selected):
        slot = stores.get()
        store = slot
        try:
            if slot and os.environ.get('PRISM_CI_MODELS'):
                key = hashlib.sha256(selected[0][2].encode()).hexdigest()[:16]
                store = VERIFICATION.with_name(f'{VERIFICATION.name}-{key}')
            for command in selected:
                output, passed = run(command, store)
                with printing:
                    print('==> ' + ' '.join(command) + ' ' + output, end='', flush=True)
                    if not passed:
                        failed.append(command)
        finally:
            stores.put(slot)

    # The longest queue bounds the total time, so it starts first.
    with ThreadPoolExecutor(jobs) as pool:
        for future in [pool.submit(run_queue, selected)
                       for selected in sorted(queues.values(), key=len, reverse=True)]:
            future.result()
    return [command for command in commands if command in failed]


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    parser.add_argument('action', choices=('list', 'run', 'prove'))
    parser.add_argument('core', nargs='?', type=Path, help='core manifest that prove checks')
    parser.add_argument('--shard', default='1/1', help='N/M selects simulation group N of M, or every M-th proof check from N')
    parser.add_argument('--jobs', type=int, default=1, help='manifests to simulate at the same time')
    parser.add_argument('--upstream', choices=tomllib.loads(CI.read_text()).get('upstream', {}),
                        help='run the cases of this upstream part instead of the per-push plan')
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error('--jobs must be at least 1')
    if (args.action == 'prove') != (args.core is not None):
        parser.error('prove needs a core manifest, and only prove takes one')
    shard, count = map(int, args.shard.split('/'))
    if not 1 <= shard <= count:
        parser.error('--shard must be N/M with N from 1 to M')
    if args.action == 'prove':
        core = args.core.resolve()
        proof.run(core, ROOT / 'build/proofs' / core.parent.name, shard=(shard, count))
        return 0
    # Model fingerprints include VERILATOR. Keep the direct probe executable
    # local to planning so simulations can still restore their compiled models.
    frontend = os.environ.get('PRISM_TEST_VERILATOR') if 'VERILATOR' not in os.environ else None
    if frontend:
        os.environ['VERILATOR'] = frontend
    try:
        runs = plan(args.upstream, (shard, count))
    finally:
        if frontend:
            del os.environ['VERILATOR']
    commands = [['make', 'sim', str(manifest), f'BENCH={bench}', f'CASE={case}']
                for manifest, bench, case in runs]
    failed = []
    if args.action == 'list':
        for command in commands:
            print(' '.join(command))
    else:
        failed = run_all(commands, args.jobs)
    for command in failed:
        print('FAIL ' + ' '.join(command[2:]), flush=True)
    print(f'{len(commands) - len(failed)} of {len(commands)} planned runs '
          + ('listed' if args.action == 'list' else 'passed'), file=sys.stderr)
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main())
