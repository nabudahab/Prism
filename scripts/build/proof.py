"""Run a component's SymbiYosys tasks or its core's riscv-formal checks.

A component can declare a SymbiYosys file and a SoC layout for its tasks.
For a core's instruction checks, riscv-formal generates the check files.

RISCV_FORMAL names a riscv-formal checkout. SBY names SymbiYosys (default sby);
Yosys with the slang plugin and the solver come from the same directory or PATH.
"""
from concurrent.futures import ThreadPoolExecutor, as_completed
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

from scripts.build.component_tests import tile_component_layout
from scripts.build.components import Components

ROOT = Path(__file__).resolve().parents[2]
SOURCES = ROOT / 'verification/proof'
SOLVER = 'bitwuzla'
TIMEOUT_SECONDS = 3600  # of one check
MAX_CYCLES = 127  # liveness runs twice as long, and riscv-formal's cycle counter stops at 255
# What a check other than insn_<name> states, printed when it fails.
RULES = {
    'reg': 'an instruction reads the last value written to its source registers',
    'pc_fwd': 'an instruction starts at the next PC of the one before it',
    'ill': 'the all-zero encoding traps and writes nothing',
    'bus_imem': 'a retired encoding is the one that the fabric returned for its address',
    'bus_dmem': 'a load returns what the fabric returned or an older store wrote',
    'liveness': 'another instruction retires after each one',
}


def tools(*, instructions=True):
    """Return the riscv-formal checkout, SymbiYosys and an environment whose PATH finds its tools first."""
    checkout = Path(os.environ.get('RISCV_FORMAL', '')).expanduser().resolve()
    if instructions and (not os.environ.get('RISCV_FORMAL') or not (checkout / 'checks/genchecks.py').is_file()):
        raise ValueError('prove: set RISCV_FORMAL to a riscv-formal checkout (docs/getting-started.md)')
    sby = shutil.which(os.path.expanduser(os.environ.get('SBY', 'sby')))
    if sby is None:
        raise ValueError('prove: put SymbiYosys on PATH or set SBY (docs/getting-started.md)')
    sby = Path(sby).resolve()
    # A tool bundle also holds other programs, so only these children search it first.
    path = os.pathsep.join((str(sby.parent), os.environ.get('PATH', '')))
    for tool in ('yosys', SOLVER):
        if shutil.which(tool, path=path) is None:
            raise ValueError(f'prove: put {tool} on PATH or beside SymbiYosys (docs/getting-started.md)')
    return checkout, sby, {**os.environ, 'PATH': path}


def model_isa(isa):
    """Return the part of the core's ISA that riscv-formal models: I, M and C."""
    base, extensions = re.match(r'rv32([ie])([a-z]*)', isa).groups()
    if base == 'e':
        raise ValueError('prove: riscv-formal has no RV32E models')
    return 'rv32i' + ''.join(letter for letter in 'mc' if letter in extensions)


def configuration(layout, cycles, stand_ins=None):
    """Return the checks.cfg text that genchecks.py reads."""
    isa = model_isa(layout.isa)
    if type(cycles) is not int or not 1 <= cycles <= MAX_CYCLES:
        raise ValueError(f'prove: proof.cycles must be an integer from 1 to {MAX_CYCLES}')
    if 'm' in isa and stand_ins is None:
        raise ValueError('prove: a core with the M extension needs proof.stand_ins (docs/verification.md)')
    # A stand-in replaces a listed source here and an included one through the first -I.
    replacements = {path.name: path for path in stand_ins.iterdir()} if stand_ins else {}
    sources = [*(replacements.get(path.name, path) for path in layout.synthesis_sources('tile')),
               SOURCES / 'rvfi_tile.sv']
    read = ' '.join(['read_slang --single-unit --allow-use-before-declare -D PRISM_RETIREMENT_RECORDS',
                     *(f'-I {path}' for path in filter(None, (stand_ins, *layout.include_dirs))),
                     '--top rvfi_tile', *map(str, sources)])
    # liveness follows one retirement. The solver picks its cycle from the first two thirds of cycles.
    return f"""[options]
isa {isa}
nret {layout.core['capabilities']['retirement_lanes']}
nbus 2
buslen 64
solver {SOLVER}

[depth]
insn {cycles}
ill {cycles}
reg 1 {cycles}
pc_fwd 1 {cycles}
bus_imem 1 {cycles}
bus_dmem 1 {cycles}
liveness 1 1 {2 * cycles}

[defines]
`define RISCV_FORMAL_ALIGNED_MEM
`define RISCV_FORMAL_ALTOPS

[defines liveness]
`define RISCV_FORMAL_TRIG_CYCLE (1 + $anyconst % {cycles - cycles // 3})
`define PRISM_PROOF_MAX_WAIT 1

[verilog-files]
{SOURCES / 'rvfi_wrapper.sv'}

[script-sources]
plugin -i slang
{read}
"""


def generate(text, checkout, output):
    """Write one SymbiYosys file per check of the checks.cfg text; return their directory."""
    core = output / 'riscv-formal/cores/prism'
    core.mkdir(parents=True, exist_ok=True)
    # genchecks.py finds its models two directories above the core's.
    for name in ('checks', 'insns'):
        link = output / 'riscv-formal' / name
        link.unlink(missing_ok=True)
        link.symlink_to(checkout / name)
    (core / 'checks.cfg').write_text(text)
    log = subprocess.run([sys.executable, checkout / 'checks/genchecks.py'], cwd=core, text=True,
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if log.returncode:
        raise RuntimeError(f'prove: genchecks.py failed:\n{log.stdout}')
    for path in (core / 'checks').glob('*.sby'):
        # vcd_sim has Yosys simulate a failure's trace; the solver writes a long one slower than it finds the bug.
        head, options, rest = path.read_text().partition('[options]\n')
        if not options:
            raise RuntimeError(f'prove: genchecks.py wrote no [options] section: {path}')
        path.write_text(f'{head}{options}timeout {TIMEOUT_SECONDS}\nvcd_sim on\n{rest}')
    return core / 'checks'


def disassemble(instruction, pc):
    """Return the instruction as assembly, or as hexadecimal without a RISC-V objdump or a RISC-V length."""
    objdump = shutil.which(os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'objdump')
    if objdump is None or instruction & 3 != 3 and instruction >> 16:
        return f'{instruction:08x}'
    with tempfile.NamedTemporaryFile() as image:
        image.write(instruction.to_bytes(4 if instruction & 3 == 3 else 2, 'little'))
        image.flush()
        text = subprocess.run([objdump, '-Dz', '-b', 'binary', '-m', 'riscv:rv32', '-M', 'numeric',
                               f'--adjust-vma={pc:#x}', image.name], text=True, capture_output=True, check=True).stdout
    # One line per instruction: address, encoding, assembly, then an address repeated after a #.
    lines = [line for line in text.splitlines() if re.match(r'\s*[0-9a-f]+:\t', line)]
    return ' '.join(lines[0].partition('#')[0].split('\t')[2:]).strip() if len(lines) == 1 else f'{instruction:08x}'


def trace_cycles(trace):
    """Yield each clock cycle of a VCD trace as signal name -> bits.

    The signals are rvfi_testbench's rvfi_*, with a slice for each retirement
    lane, and the checker's spec_*, the model's answer for the checked lane.
    SymbiYosys gives each clock cycle ten time units."""
    names, values, scope = {}, {}, []
    for line in trace.read_text().splitlines():
        words = line.split()
        if line.startswith('$scope'):
            scope.append(words[2])
        elif line.startswith('$upscope'):
            scope.pop()
        elif line.startswith('$var'):
            if (scope == ['rvfi_testbench'] and words[4].startswith('rvfi_')
                    or scope == ['rvfi_testbench', 'checker_inst'] and words[4].startswith('spec_')):
                names.setdefault(words[3], []).append(words[4])
        elif line.startswith('#') and int(line[1:]) and int(line[1:]) % 10 == 0:
            yield values
        elif line.startswith('b'):
            values.update((name, words[0][1:]) for name in names.get(words[1], ()))


def effects(field):
    """Describe the effects of one instruction, except on CSRs; field returns a value by its RVFI name."""
    if field('trap'):
        return f"traps to {field('pc_wdata'):08x}"
    result = []
    if field('pc_wdata') != (field('pc_rdata') + (4 if field('insn') & 3 == 3 else 2)) % 2**32:
        result.append(f"jumps to {field('pc_wdata'):08x}")
    if field('rd_addr'):
        result.append(f"x{field('rd_addr')} = {field('rd_wdata'):08x}")
    for mask, data, verb in (('mem_rmask', 'mem_rdata', 'reads'), ('mem_wmask', 'mem_wdata', 'writes')):
        if field(mask):
            result.append(f"{verb} {field(data):08x} at {field('mem_addr'):08x} (bytes {field(mask):04b})")
    return '; '.join(result)


def counterexample(trace, checked_lane):
    """List a trace's instructions with operands and effects, then the model's answer if the check has one.

    The list ends at the last instruction of checked_lane, or holds every lane for None."""
    lines, end, answer = [], 0, []
    for values in trace_cycles(trace):
        lanes = len(values['rvfi_valid'])
        for lane in range(lanes):
            def field(name):
                bits = values['rvfi_' + name]
                width = len(bits) // lanes
                return int(bits[len(bits) - (lane + 1) * width:len(bits) - lane * width], 2)

            def expected(name):
                return int(values['spec_' + name], 2) if 'spec_' + name in values else field(name)

            if not field('valid'):
                continue
            if field('intr'):
                lines.append('  An interrupt enters its handler:')
            operands = {f"x{field(f'{source}_addr')} = {field(f'{source}_rdata'):08x}": None
                        for source in ('rs1', 'rs2') if field(f'{source}_addr')}
            assembly = disassemble(field('insn'), field('pc_rdata'))
            summary = ' '.join(filter(None, (', '.join(operands), effects(field) and '-> ' + effects(field))))
            lines.append(f"  {field('pc_rdata'):08x}  {assembly:<28}  {summary}".rstrip())
            if checked_lane in (lane, None):
                end = len(lines)
                if 'spec_trap' in values:
                    text = 'a trap' if expected('trap') else effects(expected) or 'no effect'
                    answer = [f'  The model expects: {text}']
    return lines[:end] + answer


def prove(directory, name, sby, environment, config=None):
    """Run one check; return its status, its duration and the lines that explain a failure.

    A zero exit can also mean an expected FAIL. Require a fresh PASS and a clean exit."""
    started = time.monotonic()
    log = directory / f'{name}.log'
    # A rerun can stop before SymbiYosys replaces the last run's directory.
    file = directory / name / 'status'
    file.unlink(missing_ok=True)
    with log.open('w') as output:
        args = ['-d', directory / name, config, name] if config else [f'{name}.sby']
        result = subprocess.run([sby, '-f', *args], cwd=ROOT if config else directory, env=environment,
                                stdout=output, stderr=subprocess.STDOUT)
    words = file.read_text().split() if file.is_file() else []
    status = words[0] if words else 'ERROR'
    if status == 'PASS' and result.returncode:
        status = 'ERROR'
    trace = directory / name / 'engine_0/trace.vcd'
    text = log.read_text()
    if status == 'PASS':
        details = []
    elif status == 'FAIL' and not config and trace.is_file():
        check, lane = name.rsplit('_ch', 1)
        rule = RULES.get(check, 'the core and the model agree on this instruction')
        # liveness fails for want of a retirement, so its list holds every lane.
        lane = None if check == 'liveness' else int(lane)
        details = [f'  Rule: {rule}. This program breaks it:', *counterexample(trace, lane), f'  Waveform: {trace}']
    elif not config and 'Assumptions are unsatisfiable' in text:
        details = ['  The checked instruction cannot retire this soon after reset. Raise proof.cycles.']
    else:
        # The first error, with its source file and line when Yosys gives them.
        error = re.search(r'([^\s/]+: )?ERROR: .*|failed assertion .*|Unreached cover statement:? .*', text)
        details = [*([f'  {error[0]}'] if error else []), f'  Log: {log}']
        if config and status == 'FAIL' and trace.is_file():
            details.append(f'  Waveform: {trace}')
    return status, time.monotonic() - started, details


def run(manifest, output, case=None, jobs=None, shard=(1, 1)):
    """Run every check, or only case, which leaves out the retirement lane suffix (_ch<n>).

    shard (n, m) runs every m-th check from the n-th, so m machines share one proof."""
    record = Components().load(manifest)
    table = record.get('proof')
    native = table is not None and 'sby' in table
    if table is None or (not native and record.get('retirement_stream') is not True):
        raise ValueError(f'{manifest}: make prove needs a [proof] table with proof.sby or retirement_stream = true '
                         '(docs/verification.md)')
    output = Path(output).resolve()
    config = None
    if native:
        from scripts.build.layout import Layout
        if any(not isinstance(table.get(key), str) or not table[key] for key in ('sby', 'soc')):
            raise ValueError(f'{manifest}: proof.sby and proof.soc must name files')
        _, sby, environment = tools(instructions=False)
        layout = Layout(manifest.parent / table['soc'], build_root=output / 'layout')
        fixture = layout.tiles[0] if layout.multitile else layout
        directory = output / 'checks'
        directory.mkdir(parents=True, exist_ok=True)
        config = directory / 'component.sby'
        template = (manifest.parent / table['sby']).read_text()
        config.write_text(template.replace('{generated}', str(fixture.generated)))
        names = subprocess.run([sby, '--dumptasks', config], cwd=ROOT, env=environment,
                               text=True, stdout=subprocess.PIPE, check=True).stdout.split()
        if any(not re.fullmatch(r'[a-zA-Z0-9][a-zA-Z0-9_-]*', name) for name in names):
            raise ValueError(f'{config}: task names must use letters, digits, underscores or hyphens')
    else:
        tile = table.get('tile', record.get('test_tile'))
        if not tile:
            raise ValueError(f'{manifest}: make prove needs proof.tile or test_tile')
        stand_ins = (Path(manifest).parent / table['stand_ins']).resolve() if table.get('stand_ins') else None
        if stand_ins is not None and not stand_ins.is_dir():
            raise ValueError(f'{manifest}: proof.stand_ins is not a directory: {stand_ins}')
        checkout, sby, environment = tools()
        layout, skipped = tile_component_layout(manifest, {**record, 'test_tile': tile}, output)
        if skipped:
            raise ValueError('prove: ' + '; '.join(skipped))
        directory = generate(configuration(layout, table.get('cycles'), stand_ins), checkout, output)
        names = sorted(path.stem for path in directory.glob('*.sby'))
    total = len(names)

    def selection(name):
        return name if native else re.sub(r'_ch\d+$', '', name)

    known = sorted({selection(name) for name in names})
    if case is not None:
        if case not in known:
            raise ValueError(f'prove: unknown CASE {case}; use one of ' + ', '.join(known))
        names = [name for name in names if selection(name) == case]
    first, step = shard
    names = names[first - 1::step]
    if not names:
        raise ValueError(f'prove: shard {first}/{step} holds none of the {total} checks')
    # Start cross-instruction checks early so short instruction checks can fill the other workers.
    names.sort(key=lambda name: name.startswith('insn_'))
    failed = 0
    pool = ThreadPoolExecutor(jobs or len(os.sched_getaffinity(0)))
    try:
        pending = {pool.submit(prove, directory, name, sby, environment, config): name for name in names}
        for future in as_completed(pending):
            status, seconds, details = future.result()
            name = pending[future]
            if not native and layout.core['capabilities']['retirement_lanes'] == 1:
                name = name.removesuffix('_ch0')
            print('\n'.join([f'{status} {name} ({seconds:.0f} s)', *details]), flush=True)
            failed += status != 'PASS'
    finally:
        pool.shutdown(cancel_futures=True)  # Ctrl-C starts no further check
    if failed:
        raise RuntimeError(f'prove: {failed} of {len(names)} checks did not pass')
    bound = '' if native else f', {table["cycles"]} cycles after reset'
    print(f'PASS prove: {len(names)} of {total} checks{bound}: {manifest}', flush=True)
