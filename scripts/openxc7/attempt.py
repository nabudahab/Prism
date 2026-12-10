#!/usr/bin/env python3
"""Run one OpenXC7 place-and-route attempt, encode its bitstream and apply Prism's setup gate.

scripts/build/toolchains/openxc7.py runs this once per strategy, through
scripts/build/implementation.py, with the attempt directory as OUTPUT_DIR:

    python3 -I scripts/openxc7/attempt.py --nextpnr NEXTPNR [--chipdb CHIPDB]
        --xdc nextpnr.xdc --json post_synth.json --fasm2frames FASM2FRAMES
        --xc7frames2bit XC7FRAMES2BIT --db-root FAMILY_DB --part PART
        --uncertainty-ns NS --threads N --output-dir OUTPUT_DIR
        --strategy strategy.json [-- OPTION ...]

It runs, in OUTPUT_DIR, the openXC7 distribution's command lines:
  nextpnr-xilinx --device PART [--chipdb CHIPDB] --json JSON -o xdc=XDC
      -o fasm=top.fasm --report report.json --timing-allow-fail --threads N
      [OPTION ...] [strategy options]
  fasm2frames --part PART --db-root FAMILY_DB --sparse top.fasm > top.frames
  xc7frames2bit --part_file FAMILY_DB/PART/part.yaml --part_name PART
      --frm_file top.frames --output_file routed.bit
and writes from report.json:
  timing.json      timing_check "setup-estimate"; setup and internal_setup,
                   the worst setup slack in ns over the constrained clocks
                   (their period minus their achieved period minus NS);
                   hold and internal_hold null; and each clock's frequencies
  summary.txt      those slacks and the worst path of each clock
  timing_miss.txt  only when the setup slack is negative

nextpnr-xilinx times paths within each clock, so cross-clock paths are
reported in report.json but not gated. It writes its outputs whether or not
timing closes, so this script is the timing gate. Exit 0: setup met. Exit
1: a confirmed setup miss, after writing timing_miss.txt. Exit 2: any other
failure; a report without a constrained clock leaves no timing.json. This is
the only Prism file that reads nextpnr-xilinx's report.json. It uses only the
standard library so `python3 -I` can run it.
"""
import argparse
import json
from pathlib import Path
import subprocess
import sys

ROUTED = 'routed.bit'
MISSED = 'timing_miss.txt'
TOOL_FAILED = 2
OUTPUTS = ('top.fasm', 'top.frames', ROUTED, 'report.json', 'timing.json', 'summary.txt', MISSED)


def arguments(argv):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter,
                                     allow_abbrev=False)
    for name in ('nextpnr', 'xdc', 'json', 'fasm2frames', 'xc7frames2bit', 'db-root', 'part',
                 'uncertainty-ns', 'threads', 'output-dir', 'strategy'):
        parser.add_argument('--' + name, required=True)
    parser.add_argument('--chipdb', help='chip database; nextpnr-xilinx finds the installed one for --device')
    parser.add_argument('options', nargs='*', help='nextpnr-xilinx options, after --')
    return parser.parse_args(argv)


def run(command, stdout=None):
    print('Running:', ' '.join(command), flush=True)
    return subprocess.run(command, stdout=stdout).returncode


def number(value, name):
    if type(value) not in (int, float) or value <= 0:
        raise ValueError(f'{name} {value!r} is not a positive number')
    return value


def clock_slacks(report, uncertainty):
    """{clock: record} with each clock's constrained and achieved MHz and setup slack in ns."""
    fmax = report.get('fmax') if isinstance(report, dict) else None
    if not isinstance(fmax, dict):
        raise ValueError('report.json has no fmax table')
    clocks = {}
    for name, entry in fmax.items():
        if not isinstance(entry, dict):
            raise ValueError(f'fmax entry {name!r} is not a table')
        constraint = number(entry.get('constraint'), f'{name} constraint')
        achieved = number(entry.get('achieved'), f'{name} achieved')
        clocks[name] = {'constraint_mhz': constraint, 'achieved_mhz': achieved,
                        'setup': round(1000 / constraint - 1000 / achieved - uncertainty, 6)}
    return clocks


def worst_paths(report):
    """Lines naming the start and end of each reported critical path."""
    lines = []
    for entry in report.get('critical_paths') or []:
        if not isinstance(entry, dict):
            continue
        segments = [segment for segment in entry.get('path') or [] if isinstance(segment, dict)]
        if not segments:
            continue
        start = (segments[0].get('from') or {}).get('cell', '?')
        end = (segments[-1].get('to') or {}).get('cell', '?')
        delay = sum(segment.get('delay', 0) for segment in segments
                    if type(segment.get('delay')) in (int, float))
        lines.append(f'  {entry.get("from", "?")} -> {entry.get("to", "?")}: {delay:.3f} ns, {start} -> {end}')
    return lines


def main(argv=None):
    args = arguments(sys.argv[1:] if argv is None else argv)
    output = Path(args.output_dir)
    output.mkdir(parents=True, exist_ok=True)
    # Every result comes from this run.
    for name in OUTPUTS:
        (output / name).unlink(missing_ok=True)
    strategy = json.loads(Path(args.strategy).read_text())
    uncertainty = float(args.uncertainty_ns)
    database = Path(args.db_root)
    command = [args.nextpnr, '--device', args.part, *(['--chipdb', args.chipdb] if args.chipdb else []),
               '--json', args.json, '-o', f'xdc={args.xdc}', '-o', f'fasm={output / "top.fasm"}',
               '--report', str(output / 'report.json'), '--timing-allow-fail', '--threads', args.threads,
               *args.options, *strategy['options']]
    returncode = run(command)
    if returncode:
        print(f'nextpnr-xilinx failed (exit {returncode})', file=sys.stderr)
        return TOOL_FAILED
    try:
        report = json.loads((output / 'report.json').read_text())
        clocks = clock_slacks(report, uncertainty)
        paths = worst_paths(report)
    except (OSError, ValueError, TypeError, AttributeError) as error:
        print(f'nextpnr-xilinx wrote no usable report.json: {error}', file=sys.stderr)
        return TOOL_FAILED
    if not clocks:
        print('nextpnr-xilinx reported no constrained clock', file=sys.stderr)
        return TOOL_FAILED
    setup = min(record['setup'] for record in clocks.values())
    timing = {'strategy': strategy['strategy'], 'timing_check': 'setup-estimate', 'setup': setup, 'hold': None,
              'internal_setup': setup, 'internal_hold': None, 'uncertainty_ns': uncertainty, 'clocks': clocks}
    (output / 'timing.json').write_text(json.dumps(timing, indent=2) + '\n')
    summary = [f'OpenXC7 strategy: {strategy["strategy"]}',
               'Timing check: setup-estimate (nextpnr-xilinx, paths within each clock; no hold analysis)',
               f'Worst setup slack: {setup:.3f} ns, after {uncertainty:.3f} ns clock uncertainty',
               *(f'  {name}: {record["achieved_mhz"]:.2f} MHz achieved, {record["constraint_mhz"]:.2f} MHz '
                 f'required, setup {record["setup"]:.3f} ns' for name, record in clocks.items()),
               'Worst paths:', *paths]
    (output / 'summary.txt').write_text('\n'.join(summary) + '\n')
    with open(output / 'top.frames', 'w') as frames:
        returncode = run([args.fasm2frames, '--part', args.part, '--db-root', str(database), '--sparse',
                          str(output / 'top.fasm')], stdout=frames)
    if returncode:
        print(f'fasm2frames failed (exit {returncode})', file=sys.stderr)
        return TOOL_FAILED
    returncode = run([args.xc7frames2bit, '--part_file', str(database / args.part / 'part.yaml'),
                      '--part_name', args.part, '--frm_file', str(output / 'top.frames'),
                      '--output_file', str(output / ROUTED)])
    if returncode or not (output / ROUTED).is_file():
        print(f'xc7frames2bit did not write {ROUTED} (exit {returncode})', file=sys.stderr)
        (output / ROUTED).unlink(missing_ok=True)
        return TOOL_FAILED
    if setup < 0:
        message = '\n'.join([f'System setup timing did not close at its declared clocks (setup {setup:.3f} ns, '
                             'nextpnr-xilinx estimate).', *summary[3:]])
        (output / MISSED).write_text(message + '\n')
        print(message, file=sys.stderr)
        return 1
    print('\n'.join(summary), flush=True)
    return 0


if __name__ == '__main__':
    sys.exit(main())
