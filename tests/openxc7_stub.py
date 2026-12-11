#!/usr/bin/env python3
"""Stand in for Yosys, nextpnr-xilinx, fasm2frames and xc7frames2bit in framework tests.

Copy this file under the tool's name; the name it runs as selects the tool. Each validates its arguments as the tool's command line does and fails
with exit 1 and a message on stderr:

yosys -V prints a version. yosys -m slang -s SCRIPT runs a script of
read_verilog -lib, read_slang (existing source files and --top), read_verilog
-sv (existing files; their `module NAME` lines), synth_xilinx (-top naming a
module read), tee -q -o FILE stat -json and write_json FILE, writing a
Yosys-shaped stat JSON and a netlist JSON with the top module in the working
directory. Script arguments are split on whitespace, without quoting.

nextpnr-xilinx --version prints a version. Otherwise it needs --device, --json,
-o xdc=FILE and -o fasm=FILE and accepts --chipdb, --report,
--timing-allow-fail, --threads and --seed. The XDC may hold only set_property
-dict {PACKAGE_PIN .. IOSTANDARD ..} [get_ports ...] and create_clock -period P
[get_ports|get_nets NAME]; each clock is named after its port or net. It
writes the FASM and, with --report, report.json whose fmax gives each clock
its constraint (1000 / period MHz) and the achieved MHz from the JSON file
OPENXC7_STUB_REPORT names:
  {"default": {"<clock>": MHz, "*": MHz}, "--seed": {...}, "no_fmax": false}
"*" applies to clocks without their own entry (default 500 MHz); an entry keyed
by an option on the command line replaces those values; with no_fmax the
report holds no fmax table. A clock that misses its constraint fails the run
unless --timing-allow-fail is given.

fasm2frames --part PART --db-root DB [--sparse] FASM [FRAMES] reads
DB/PART/part.yaml and writes frames to FRAMES or stdout. xc7frames2bit
--part_file FILE --part_name PART --frm_file FRAMES --output_file BIT writes
the image. OPENXC7_STUB_LOG, when set, names a file that receives each tool
name and argv as one JSON line.
"""
import json
import os
from pathlib import Path
import re
import sys


class Rejected(Exception):
    pass


def ensure(condition, message):
    if not condition:
        raise Rejected(message)


def options(words, names, flags=(), positional=0, repeated=()):
    """Parse --NAME VALUE pairs from NAMES, bare FLAGS and up to POSITIONAL trailing words; REPEATED collect lists."""
    values, rest = {}, []
    index = 0
    while index < len(words):
        word = words[index]
        if word in flags:
            values[word] = True
            index += 1
        elif word in names:
            ensure(index + 1 < len(words), f'option {word} requires a value')
            if word in repeated:
                values.setdefault(word, []).append(words[index + 1])
            else:
                ensure(word not in values, f'duplicate option {word}')
                values[word] = words[index + 1]
            index += 2
        else:
            ensure(not word.startswith('-'), f'unrecognised option {word}')
            rest.append(word)
            index += 1
    ensure(len(rest) <= positional, f'unexpected arguments {rest[positional:]}')
    return values, rest


def yosys(argv):
    if argv == ['-V']:
        print('Yosys 0.0 (openxc7 stub)')
        return
    values, _ = options(argv, ('-m', '-s'))
    ensure(values.get('-m') == 'slang', 'read_slang needs -m slang')
    script = Path(values['-s'])
    modules, top = set(), None
    commands = [line.strip() for line in script.read_text().splitlines() if line.strip() and not line.startswith('#')]
    for line in commands:
        words = line.split()
        sources = [word for index, word in enumerate(words[1:], 1)
                   if not word.startswith('-') and words[index - 1] not in ('-D', '-I', '--top')]
        if words[0] in ('read_slang', 'read_verilog') and '-lib' not in words:
            ensure(sources, f'{words[0]} has no sources')
            for source in sources:
                ensure(Path(source).is_file(), f'cannot open {source}')
        if words[0] == 'read_verilog':
            ensure('-lib' in words or '-sv' in words, 'read_verilog needs -lib or -sv')
            if '-sv' in words:
                modules.update(re.findall(r'^module (\w+)', '\n'.join(Path(source).read_text() for source in sources),
                                          re.MULTILINE))
        elif words[0] == 'read_slang':
            ensure('--top' in words, 'read_slang needs --top')
            modules.add(words[words.index('--top') + 1])
        elif words[0] == 'synth_xilinx':
            top = words[words.index('-top') + 1]
            ensure(top in modules, f'synth_xilinx -top {top} was not read')
        elif words[0] == 'tee' and words[1:3] == ['-q', '-o'] and words[4:] == ['stat', '-json']:
            Path(words[3]).write_text(json.dumps({'design': {'num_cells': 7, 'num_cells_by_type': {
                'LUT6': 3, 'LUT2': 1, 'FDRE': 2, 'CARRY4': 1, 'MMCME2_BASE': 0}}}))
        elif words[0] == 'write_json':
            ensure(top is not None, 'write_json before synthesis')
            Path(words[1]).write_text(json.dumps({'creator': 'stub', 'modules': {top: {'cells': {}}}}))
        else:
            raise Rejected(f'unknown command {words[0]}')


def constrained_clocks(xdc):
    """{name: period} of the create_clock commands; reject other commands."""
    clocks = {}
    for line in Path(xdc).read_text().splitlines():
        line = line.strip()
        if not line or line.startswith('#'):
            continue
        if line.startswith('set_property'):
            ensure(re.fullmatch(r'set_property -dict \{(?:(?:PACKAGE_PIN|IOSTANDARD) \S+ ?)+\} \[get_ports .+\]',
                                line), f'unsupported XDC: {line}')
            continue
        match = re.fullmatch(r'create_clock(?: -name \S+)? -period ([0-9.]+) \[get_(?:ports|nets) \{?([^]}]+)\}?\]',
                             line)
        ensure(match, f'unsupported XDC command: {line}')
        clocks[match.group(2)] = float(match.group(1))
    return clocks


def nextpnr(argv):
    if argv == ['--version']:
        print('nextpnr-xilinx -- Next Generation Place and Route (Version stub)')
        return
    values, _ = options(argv, ('--device', '--chipdb', '--json', '--report', '--threads', '--seed', '-o'),
                        flags=('--timing-allow-fail',), repeated=('-o',))
    for option in values.pop('-o', []):
        name, _, value = option.partition('=')
        ensure(name in ('xdc', 'fasm') and value and name not in values, f'invalid -o {option}')
        values[name] = value
    for name in ('--device', '--json', 'xdc', 'fasm'):
        ensure(name in values, f'missing {name}')
    for name in ('--chipdb', 'xdc', '--json'):
        ensure(name not in values or Path(values[name]).is_file(), f'failed to open {values.get(name)}')
    ensure(values.get('--threads', '1').isdigit(), 'invalid --threads')
    ensure(values.get('--seed', '1').isdigit(), 'invalid --seed')
    ensure(json.loads(Path(values['--json']).read_text()).get('modules'), 'netlist has no modules')
    clocks = constrained_clocks(values['xdc'])
    control = json.loads(Path(os.environ['OPENXC7_STUB_REPORT']).read_text())
    achieved = dict(control.get('default', {}))
    for option, entry in control.items():
        if option in values:
            achieved.update(entry)
    fmax = {name: {'achieved': achieved.get(name, achieved.get('*', 500.0)), 'constraint': 1000 / period}
            for name, period in clocks.items()}
    Path(values['fasm']).write_text('CLBLL_L_X2Y1.SLICEL_X0.ALUT.INIT[63:0] = 64\'h1\n')
    report = {'utilization': {'SLICE_LUTX': {'used': 4, 'available': 32600}},
              'critical_paths': [{'from': f'posedge {name}', 'to': f'posedge {name}',
                                  'path': [{'type': 'clk-to-q', 'delay': 0.5, 'from': {'cell': 'launch_reg'},
                                            'to': {'cell': 'launch_reg'}},
                                           {'type': 'routing', 'delay': 1.25, 'net': 'data',
                                            'from': {'cell': 'launch_reg'}, 'to': {'cell': 'capture_reg'}}]}
                                 for name in clocks]}
    if not control.get('no_fmax'):
        report['fmax'] = fmax
    if '--report' in values:
        Path(values['--report']).write_text(json.dumps(report))
    failing = [name for name, entry in fmax.items() if entry['achieved'] < entry['constraint']]
    ensure(not failing or '--timing-allow-fail' in values, f'Max frequency for clock {failing} FAIL')


def fasm2frames(argv):
    values, rest = options(argv, ('--part', '--db-root'), flags=('--sparse',), positional=2)
    ensure(rest, 'fasm2frames needs a FASM file')
    ensure((Path(values['--db-root']) / values['--part'] / 'part.yaml').is_file(), 'part not in database')
    text = f'0x00000000 {Path(rest[0]).read_text().count(chr(10))}\n'
    if len(rest) == 2:
        Path(rest[1]).write_text(text)
    else:
        sys.stdout.write(text)


def frames2bit(argv):
    values, _ = options(argv, ('--part_file', '--part_name', '--frm_file', '--output_file'))
    for name in ('--part_file', '--part_name', '--frm_file', '--output_file'):
        ensure(name in values, f'missing {name}')
    ensure(Path(values['--part_file']).is_file() and Path(values['--frm_file']).is_file(), 'cannot open inputs')
    Path(values['--output_file']).write_bytes(b'bitstream of ' + Path(values['--frm_file']).read_bytes())


TOOLS = {'yosys': yosys, 'nextpnr-xilinx': nextpnr, 'fasm2frames': fasm2frames, 'xc7frames2bit': frames2bit}


def main():
    tool = Path(sys.argv[0]).name
    if os.environ.get('OPENXC7_STUB_LOG'):
        with open(os.environ['OPENXC7_STUB_LOG'], 'a') as log:
            log.write(json.dumps([tool, *sys.argv[1:]]) + '\n')
    try:
        TOOLS[tool](sys.argv[1:])
    except (Rejected, OSError, ValueError, IndexError, KeyError) as error:
        print(f'{tool}: {error}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
