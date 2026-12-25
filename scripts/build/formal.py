"""Check a core against riscv-formal's RISC-V models with SymbiYosys.

make formal calls run with a core component manifest. The core's [formal] table
names the tile to check and each check's cycle bounds; verification/formal
converts the tile's retirement records to the interface riscv-formal reads.
riscv-formal's genchecks.py writes one SymbiYosys file per check.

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
import time

from scripts.build.component_tests import tile_component_layout
from scripts.build.components import Components

ROOT = Path(__file__).resolve().parents[2]
SOURCES = ROOT / 'verification/formal'
TIMEOUT_SECONDS = 3600  # of one check


def tools():
    """Return the riscv-formal checkout and an environment whose PATH finds SymbiYosys first."""
    checkout = Path(os.environ.get('RISCV_FORMAL', '')).expanduser().resolve()
    if not os.environ.get('RISCV_FORMAL') or not (checkout / 'checks/genchecks.py').is_file():
        raise ValueError('formal: set RISCV_FORMAL to a riscv-formal checkout (docs/verification.md)')
    sby = shutil.which(os.environ.get('SBY', 'sby'))
    if sby is None:
        raise ValueError('formal: put SymbiYosys on PATH or set SBY (docs/verification.md)')
    # A tool bundle also holds other programs, so only these children search it first.
    path = os.pathsep.join((str(Path(sby).resolve().parent), os.environ.get('PATH', '')))
    return checkout, {**os.environ, 'PATH': path}


def model_isa(isa):
    """Return the part of the core's ISA that riscv-formal models: I, M and C."""
    base, extensions = re.match(r'rv32([ie])([a-z]*)', isa).groups()
    if base == 'e':
        raise ValueError('formal: riscv-formal has no RV32E models')
    return 'rv32i' + ''.join(letter for letter in 'mc' if letter in extensions)


def configuration(layout, table, includes):
    """Return the checks.cfg text that genchecks.py reads."""
    isa = model_isa(layout.isa)
    directories = [*includes, *layout.include_dirs]
    sources = [*layout.synthesis_sources('tile'), SOURCES / 'rvfi_tile.sv']
    read = ' '.join(['read_slang --single-unit --allow-use-before-declare -D PRISM_RETIREMENT_RECORDS',
                     *(f'-I {path}' for path in directories), '--top rvfi_tile', *map(str, sources)])
    depths = '\n'.join(' '.join(map(str, [name, *cycles])) for name, cycles in table['depth'].items())
    # Multiply and divide are checked as the simpler operations that the core's stand-ins compute.
    alternative = '`define RISCV_FORMAL_ALTOPS\n' if 'm' in isa else ''
    return f"""[options]
isa {isa}
nret {layout.core['capabilities']['retirement_lanes']}
nbus 2
buslen 64

[depth]
{depths}

[defines]
`define RISCV_FORMAL_ALIGNED_MEM
{alternative}
[defines liveness]
`define PRISM_FORMAL_MAX_WAIT 1

[verilog-files]
{SOURCES / 'rvfi_wrapper.sv'}

[script-sources]
plugin -i slang
{read}
"""


def generate(layout, table, includes, checkout, output):
    """Write one SymbiYosys file per check; return their directory."""
    workspace = output / 'riscv-formal'
    core = workspace / 'cores/prism'
    core.mkdir(parents=True, exist_ok=True)
    # genchecks.py finds its models two directories above the core's.
    for name in ('checks', 'insns'):
        link = workspace / name
        link.unlink(missing_ok=True)
        link.symlink_to(checkout / name)
    (core / 'checks.cfg').write_text(configuration(layout, table, includes))
    log = subprocess.run([sys.executable, checkout / 'checks/genchecks.py'], cwd=core, text=True,
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if log.returncode:
        raise RuntimeError(f'formal: genchecks.py failed:\n{log.stdout}')
    for path in (core / 'checks').glob('*.sby'):
        path.write_text(path.read_text().replace('[options]\n', f'[options]\ntimeout {TIMEOUT_SECONDS}\n', 1))
    return core / 'checks'


def prove(directory, name, environment):
    """Run one check; return its status and duration. The .sby files expect PASS or FAIL alike."""
    started = time.monotonic()
    with (directory / f'{name}.log').open('w') as log:
        subprocess.run(['sby', '-f', f'{name}.sby'], cwd=directory, env=environment, stdout=log,
                       stderr=subprocess.STDOUT)
    status = directory / name / 'status'
    return (status.read_text().split() or ['ERROR'])[0] if status.is_file() else 'ERROR', time.monotonic() - started


def run(manifest, output, case=None, jobs=None):
    """Prove every configured check, or those whose name case matches without its channel suffix."""
    checkout, environment = tools()
    record = Components().load(manifest)
    table = record.get('formal')
    if table is None:
        raise ValueError(f'{manifest}: make formal needs a [formal] table')
    output = Path(output).resolve()
    layout, skipped = tile_component_layout(manifest, {**record, 'test_tile': table['tile']}, output)
    if skipped:
        raise ValueError('formal: ' + '; '.join(skipped))
    includes = [(Path(manifest).parent / path).resolve() for path in table.get('include_dirs', [])]
    directory = generate(layout, table, includes, checkout, output)
    names = sorted(path.stem for path in directory.glob('*.sby'))
    if case is not None:
        names = [name for name in names if case in (name, re.sub(r'_ch\d+$', '', name))]
        if not names:
            raise ValueError(f'formal: no check is named {case}; see {directory}')
    failed = []
    with ThreadPoolExecutor(jobs or os.cpu_count()) as pool:
        pending = {pool.submit(prove, directory, name, environment): name for name in names}
        for future in as_completed(pending):
            name = pending[future]
            status, seconds = future.result()
            print(f'{status} {name} ({seconds:.0f} s)', flush=True)
            if status != 'PASS':
                failed.append(name)
    if failed:
        raise RuntimeError(f'formal: {len(failed)} of {len(names)} checks did not pass: ' + ', '.join(sorted(failed)) +
                           f'. Each has a log and any counterexample trace below {directory}')
    print(f'PASS formal {len(names)} checks: {manifest}', flush=True)
