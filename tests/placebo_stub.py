#!/usr/bin/env python3
"""Stand in for Placebo's synth and bitstream commands in framework tests.

It validates arguments and the design file as Placebo's command line does:
option pairs from each command's allowed set without repeats; --frontend
yosys|slang, --retime-dsp on|off and a positive --lut-depth-target; a design
file with schema_version = 1, no unknown keys, the supported part, exactly one
of netlist or sources (sources need top; top, include_dirs and defines need
sources), paths relative to the file and, for bitstream, constraints, a graph
with its .nodes index, a database directory, 1..64 workers and no RTL options
on a netlist. Errors go to stderr as `placebo: <message>` with exit 1.

synth writes a structural Verilog placeholder and a final stderr JSON line of
resource counts. bitstream writes the image and, with --evidence-dir,
report.json whose routed_timing comes from the JSON file PLACEBO_STUB_REPORT
names:
  {"default": {"setup_ps": N, "hold_ps": N, "internal_setup_ps": N, "internal_hold_ps": N},
   "--OPTION": {...}, "null_timing": false}
An entry keyed by an option given on the command line replaces the default
slacks; with null_timing the report holds "routed_timing": null.
PLACEBO_STUB_PART is the supported part. PLACEBO_STUB_LOG, when set, names a
file that receives each argv as one JSON line.
"""
import json
import os
from pathlib import Path
import sys
import tomllib

ALLOWED = {
    'synth': ('--design', '--output', '--frontend', '--yosys', '--retime-dsp', '--lut-depth-target'),
    'bitstream': ('--design', '--graph', '--db-root', '--workers', '--evidence-dir', '--output', '--frontend',
                  '--yosys', '--retime-dsp', '--lut-depth-target'),
}
FIELDS = {'schema_version', 'netlist', 'sources', 'top', 'part', 'constraints', 'include_dirs', 'defines'}
RTL_OPTIONS = ('--frontend', '--retime-dsp', '--lut-depth-target')


class Rejected(Exception):
    pass


def ensure(condition, message):
    if not condition:
        raise Rejected(message)


def read_design(path):
    data = tomllib.loads(Path(path).read_text())
    ensure(set(data) <= FIELDS, 'unknown field ' + ', '.join(sorted(set(data) - FIELDS)))
    ensure(data.get('schema_version') == 1, f'unknown design schema version {data.get("schema_version")}')
    ensure(data.get('part', os.environ['PLACEBO_STUB_PART']) == os.environ['PLACEBO_STUB_PART'], 'unsupported device')
    ensure(('netlist' in data) != ('sources' in data), 'design must specify exactly one of netlist or sources')
    if 'sources' in data:
        ensure(bool(data['sources']), 'no RTL source files specified')
        ensure(bool(str(data.get('top', '')).strip()), 'RTL design requires top')
    else:
        ensure('top' not in data and not data.get('include_dirs') and not data.get('defines'),
               'top, include_dirs and defines require RTL sources')
    directory = Path(path).parent
    for key in ('netlist', 'constraints'):
        if key in data:
            data[key] = directory / data[key]
    data['sources'] = [directory / source for source in data.get('sources', [])]
    for input_path in [*data['sources'], *(data[key] for key in ('netlist', 'constraints') if key in data)]:
        ensure(Path(input_path).is_file(), f'reading {input_path}')
    return data


def report(options):
    control = json.loads(Path(os.environ['PLACEBO_STUB_REPORT']).read_text())
    if control.get('null_timing'):
        return {'routed_timing': None}
    slacks = dict(control.get('default', {}))
    for option, values in control.items():
        if option in options:
            slacks.update(values)
    setup, hold = slacks.get('setup_ps', 500), slacks.get('hold_ps', 50)
    return {'routed_timing': {
        'setup': {'wns_ps': setup, 'tns_ps': min(setup, 0)},
        'hold': {'whs_ps': hold, 'ths_ps': min(hold, 0)},
        'path_groups': {'internal_clocks': {'setup_wns_ps': slacks.get('internal_setup_ps', setup),
                                            'hold_whs_ps': slacks.get('internal_hold_ps', hold)}},
        'worst_setup_endpoints': [{'slack_ps': setup, 'cell_ps': 400, 'route_ps': 900, 'estimate_ps': 850,
                                   'connections': [{'net': 'launch_q', 'delay_ps': 300},
                                                   {'net': 'capture_d', 'delay_ps': 600}]}],
        'worst_hold_sinks': [{'net': 'capture_d', 'sink': 'capture_reg/D', 'hold_slack_ps': hold}]}}


def run(argv):
    ensure(argv and argv[0] in ALLOWED, 'unsupported command. Run placebo --help')
    command, words = argv[0], argv[1:]
    options = {}
    for index in range(0, len(words), 2):
        pair = words[index:index + 2]
        ensure(len(pair) == 2 and pair[0] in ALLOWED[command], f'invalid argument {pair[0]}')
        ensure(pair[0] not in options, f'duplicate {pair[0]}')
        options[pair[0]] = pair[1]
    for name in ('--design', '--output', *(('--graph', '--db-root') if command == 'bitstream' else ())):
        ensure(name in options, f'missing {name}')
    ensure(options.get('--frontend', 'yosys') in ('yosys', 'slang'), 'invalid --frontend value')
    ensure(options.get('--retime-dsp', 'off') in ('on', 'off'), 'invalid --retime-dsp value')
    depth = options.get('--lut-depth-target', '1')
    ensure(depth.isdigit() and int(depth) > 0, 'invalid --lut-depth-target value')
    output = Path(options['--output'])
    ensure(output.parent.is_dir(), f'{output.parent} does not exist')
    design = read_design(options['--design'])
    if command == 'synth':
        ensure(design['sources'], 'synth requires an RTL design')
        output.write_text(f'module {design["top"]}();\nendmodule\n')
        print(json.dumps({'total_s': 0.1, 'luts': 120, 'ffs': 64, 'carry4': 4, 'muxf7': 2, 'muxf8': 1,
                          'ramb36': 1, 'dsp48': 0}), file=sys.stderr)
        return
    ensure('constraints' in design, 'bitstream requires constraints')
    graph = Path(options['--graph'])
    ensure(graph.is_file() and graph.with_suffix('.nodes').is_file(), f'reading {graph}')
    ensure(Path(options['--db-root']).is_dir(), f'reading {options["--db-root"]}')
    workers = options.get('--workers', '1')
    ensure(workers.isdigit() and 1 <= int(workers) <= 64, 'workers must be in 1..=64')
    if 'netlist' in design:
        for name in RTL_OPTIONS:
            ensure(name not in options, f'{name} requires an RTL design')
    result = report(options)
    if '--evidence-dir' in options:
        evidence = Path(options['--evidence-dir'])
        evidence.mkdir(parents=True, exist_ok=True)
        (evidence / 'report.json').write_text(json.dumps(result))
    output.write_bytes(b'bitstream of ' + ' '.join(sorted(options)).encode())
    print(json.dumps(result), file=sys.stderr)


def main():
    argv = sys.argv[1:]
    if os.environ.get('PLACEBO_STUB_LOG'):
        with open(os.environ['PLACEBO_STUB_LOG'], 'a') as log:
            log.write(json.dumps(argv) + '\n')
    if argv in ([], ['--help']):
        print('Usage: placebo synth|bitstream ...')
        return 0
    if argv == ['--version']:
        print('placebo 0.0.0-stub')
        return 0
    try:
        run(argv)
    except (Rejected, OSError, ValueError, tomllib.TOMLDecodeError) as error:
        print(f'placebo: {error}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
