#!/usr/bin/env python3
"""Run one Placebo place-and-route attempt and apply Prism's timing gate to its report.

scripts/build/toolchains/placebo.py runs this once per strategy, through
scripts/build/implementation.py, with the attempt directory as OUTPUT_DIR:

    python3 -I scripts/placebo/attempt.py --placebo PLACEBO --design design.toml
        --graph GRAPH --db-root DIR --workers N --output-dir OUTPUT_DIR
        --strategy strategy.json [-- OPTION ...]

It runs `placebo bitstream` with the trailing OPTIONs and then the strategy's
options, writing routed.bit and OUTPUT_DIR/evidence/ (placement, routes, FASM
and report.json). From report.json it writes, in OUTPUT_DIR:
  report.json      a copy of Placebo's work report
  timing.json      worst setup and hold slack over every timed path, and
                   internal_setup and internal_hold over register-to-register
                   paths, in ns (null where no path exists)
  summary.txt      those slacks with the worst setup endpoints and hold sinks
  timing_miss.txt  only when setup or hold slack is negative

Placebo writes the bitstream whether or not timing closes, so this script is
the timing gate. Exit 0: timing met. Exit 1: a confirmed miss, after writing
timing_miss.txt. Exit 2: any other failure; a report without routed timing
leaves no timing.json. This is the only Prism file that reads Placebo's
report.json. It uses only the standard library so `python3 -I` can run it.
"""
import argparse
import json
from pathlib import Path
import shutil
import subprocess
import sys

ROUTED = 'routed.bit'
MISSED = 'timing_miss.txt'
TOOL_FAILED = 2
# Endpoints listed per check in summary.txt and timing_miss.txt.
SHOWN = 3


def arguments(argv):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter,
                                     allow_abbrev=False)
    for name in ('placebo', 'design', 'graph', 'db-root', 'workers', 'output-dir', 'strategy'):
        parser.add_argument('--' + name, required=True)
    parser.add_argument('options', nargs='*', help='placebo bitstream options, after --')
    return parser.parse_args(argv)


def nanoseconds(value):
    """A picosecond slack from report.json in ns; None stays None, anything else but a number is malformed."""
    if value is None:
        return None
    if type(value) not in (int, float):
        raise ValueError(f'slack {value!r} is not a number')
    return value / 1000


def shown(value):
    return 'no path' if value is None else f'{value:.3f} ns'


def field(record, *keys):
    for key in keys:
        if not isinstance(record, dict):
            return None
        record = record.get(key)
    return record


def worst_paths(routed_timing):
    """Lines naming the worst setup endpoints and hold sinks of routed_timing."""
    lines = []
    for entry in (routed_timing.get('worst_setup_endpoints') or [])[:SHOWN]:
        nets = [hop.get('net') for hop in entry.get('connections') or [] if isinstance(hop, dict) and hop.get('net')]
        path = f'{nets[0]} -> {nets[-1]}' if nets else 'path without routed connections'
        lines.append(f'  setup {shown(nanoseconds(entry.get("slack_ps")))}: {path}')
    for entry in (routed_timing.get('worst_hold_sinks') or [])[:SHOWN]:
        lines.append(f'  hold {shown(nanoseconds(entry.get("hold_slack_ps")))}: net {entry.get("net")} '
                     f'at {entry.get("sink")}')
    return lines


def main(argv=None):
    args = arguments(sys.argv[1:] if argv is None else argv)
    output = Path(args.output_dir)
    output.mkdir(parents=True, exist_ok=True)
    evidence = output / 'evidence'
    # Every result comes from this run.
    for name in (ROUTED, 'report.json', 'timing.json', 'summary.txt', MISSED):
        (output / name).unlink(missing_ok=True)
    shutil.rmtree(evidence, ignore_errors=True)
    strategy = json.loads(Path(args.strategy).read_text())
    command = [args.placebo, 'bitstream', '--design', args.design, '--graph', args.graph, '--db-root', args.db_root,
               '--workers', args.workers, '--evidence-dir', str(evidence), '--output', str(output / ROUTED),
               *args.options, *strategy['options']]
    print('Running:', ' '.join(command), flush=True)
    returncode = subprocess.run(command).returncode
    if returncode:
        print(f'placebo bitstream failed (exit {returncode})', file=sys.stderr)
        return TOOL_FAILED
    try:
        report = json.loads((evidence / 'report.json').read_text())
    except (OSError, ValueError) as error:
        print(f'placebo bitstream wrote no readable report.json: {error}', file=sys.stderr)
        return TOOL_FAILED
    shutil.copyfile(evidence / 'report.json', output / 'report.json')
    routed_timing = report.get('routed_timing') if isinstance(report, dict) else None
    if not isinstance(routed_timing, dict):
        print('placebo bitstream reported no routed timing', file=sys.stderr)
        return TOOL_FAILED
    try:
        timing = {'strategy': strategy['strategy'],
                  'setup': nanoseconds(field(routed_timing, 'setup', 'wns_ps')),
                  'hold': nanoseconds(field(routed_timing, 'hold', 'whs_ps')),
                  'internal_setup': nanoseconds(field(routed_timing, 'path_groups', 'internal_clocks', 'setup_wns_ps')),
                  'internal_hold': nanoseconds(field(routed_timing, 'path_groups', 'internal_clocks', 'hold_whs_ps'))}
        paths = worst_paths(routed_timing)
    except (ValueError, TypeError, AttributeError) as error:
        print(f'placebo bitstream reported malformed routed timing: {error}', file=sys.stderr)
        return TOOL_FAILED
    (output / 'timing.json').write_text(json.dumps(timing, indent=2) + '\n')
    summary = [f'Placebo strategy: {strategy["strategy"]}',
               f'Worst setup slack: {shown(timing["setup"])}',
               f'Worst hold slack: {shown(timing["hold"])}',
               f'Register-to-register setup slack: {shown(timing["internal_setup"])}',
               f'Register-to-register hold slack: {shown(timing["internal_hold"])}',
               'Worst paths:', *paths]
    (output / 'summary.txt').write_text('\n'.join(summary) + '\n')
    if not (output / ROUTED).is_file():
        print(f'placebo bitstream exited 0 without {ROUTED}', file=sys.stderr)
        return TOOL_FAILED
    if timing['setup'] is None or timing['hold'] is None:
        print('System timing could not be checked: missing setup/hold paths', file=sys.stderr)
        return TOOL_FAILED
    if timing['setup'] < 0 or timing['hold'] < 0:
        message = '\n'.join([f'System setup/hold timing did not close at its declared clocks '
                             f'(setup {timing["setup"]:.3f} ns; hold {timing["hold"]:.3f} ns).', 'Worst paths:', *paths])
        (output / MISSED).write_text(message + '\n')
        print(message, file=sys.stderr)
        return 1
    print('\n'.join(summary), flush=True)
    return 0


if __name__ == '__main__':
    sys.exit(main())
