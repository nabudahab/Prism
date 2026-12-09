"""Plan and run CI's integration simulations from tests/ci.toml.

A case's covers tags name the parts it checks. The case runs on the first listed
SoC manifest where it applies, then on a later manifest only when that manifest
installs an implementation of a covered part the case has not run with. A
tile's implementation is its core RTL and caches, so a manifest that changes
only ISA extensions adds only the cases those extensions select. Each listed
system runs the system cases no earlier system selects. Planning fails when a
case runs nowhere or a listed manifest adds no run.

Run: PYTHONPATH=.:verification python3 tests/ci_plan.py list
     PYTHONPATH=.:verification python3 tests/ci_plan.py run --shard 1/3
"""
import argparse
from pathlib import Path
import subprocess
import sys
import tempfile
import tomllib

from scripts.build import system_tests
from scripts.build.bench_bindings import covered_parts
from scripts.build.bench_cases import available, integration_benches
from scripts.build.layout import Layout
from scripts.build.system import load_system

ROOT = Path(__file__).resolve().parents[1]
CI = ROOT / 'tests/ci.toml'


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


def plan():
    """Return (manifest, bench, case) runs, or raise ValueError naming every coverage gap."""
    listed = tomllib.loads(CI.read_text())
    socs, systems = ([(CI.parent / name).resolve() for name in listed[key]] for key in ('socs', 'systems'))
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

        def soc_parts(soc, key):
            case = records[soc].get(key)
            if case is None:
                return None
            return {(tag, part) for tag in case.get('covers', []) for part in implementations(layout(soc), tag)}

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
    return [(manifest.relative_to(ROOT), bench, case) for runs, _, _ in results for manifest, bench, case in runs]


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    parser.add_argument('action', choices=('list', 'run'))
    parser.add_argument('--shard', default='1/1', help='N/M runs every M-th planned simulation starting at N')
    args = parser.parse_args()
    shard, count = map(int, args.shard.split('/'))
    # Slice the stable plan so CI shards own disjoint command positions.
    commands = [['make', 'sim', str(manifest), f'BENCH={bench}', f'CASE={case}']
                for manifest, bench, case in plan()][shard - 1::count]
    failed = []
    for command in commands:
        print(('' if args.action == 'list' else '==> ') + ' '.join(command), flush=True)
        if args.action == 'list':
            continue
        # A runner that skips the planned case names its bench. CI provides every
        # tool such a case needs, so that SKIP fails the run even though make sim
        # exits 0. A bench's own SKIP lines name workloads its SoC cannot host.
        runner_skip = 'SKIP ' + command[3].removeprefix('BENCH=') + ' '
        process = subprocess.Popen(command, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        skipped = False
        for line in process.stdout:
            print(line, end='', flush=True)
            skipped = skipped or line.startswith(runner_skip)
        if process.wait() or skipped:
            failed.append(' '.join(command[2:]))
    for line in failed:
        print('FAIL ' + line, flush=True)
    print(f'{len(commands) - len(failed)} of {len(commands)} planned runs '
          + ('listed' if args.action == 'list' else 'passed'), file=sys.stderr)
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main())
