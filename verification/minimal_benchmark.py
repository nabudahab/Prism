"""Measure IPC for the benchmarks/*.c RAM programs with firmware counters.

For make benchmark, benchmark.py calls run_suite when any tile's core manifest
sets retirement_stream = false or the caller passes ARGS=--counters. Firmware reads
mcycle and minstret at each region boundary and stores the deltas in RAM. The
counts include snapshot overhead. The runner executes each workload once and
fails when its status word is not BENCHMARK_OK, a count is zero, or a tile
profile's cycle count differs from the mcycle delta. The measurement has no
Spike check.

Writes results.json with the counters, IPC and build identity, and keeps each
workload's simulator log and final RAM dump.
"""

import hashlib
import json
import os
import re
from pathlib import Path
import struct
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from scripts.build import cache_analysis, isa, performance
from scripts.build.artifacts import (MODEL_WARNINGS, compiler_flags, execute, reset_case, store,
                                     verilator_environment, verilator_jobs)
from program_io import build_fingerprint, benchmark_programs

# A local header imports the shared workload ABI and replaces its marker
# macros. MEASURE_START clears mcountinhibit first, because a core may reset
# with its counters inhibited. The labels sit on the mcycle reads so a bench
# can profile the same window. Unsigned 32-bit subtraction accounts for
# counter wraparound.
HEADER = r'''#include "@COMMON@"
volatile uint32_t benchmark_cycles,benchmark_instructions,benchmark_cycle_start,benchmark_instruction_start;
#undef MEASURE_START
#undef MEASURE_END
#define MEASURE_START() do { uint32_t c,i; __asm__ volatile("csrwi mcountinhibit,0\n.global benchmark_counter_start\nbenchmark_counter_start:\ncsrr %0,mcycle\ncsrr %1,minstret" : "=r"(c),"=r"(i) :: "memory"); benchmark_cycle_start=c;benchmark_instruction_start=i; } while(0)
#define MEASURE_END() do { uint32_t c,i; __asm__ volatile(".global benchmark_counter_end\nbenchmark_counter_end:\ncsrr %0,mcycle\ncsrr %1,minstret" : "=r"(c),"=r"(i) :: "memory"); benchmark_cycles=c-benchmark_cycle_start;benchmark_instructions=i-benchmark_instruction_start; } while(0)
'''
# Link the same startup code as benchmark.py. A different startup length
# shifts every workload address, and instruction-cache conflicts depend on
# those addresses.
STARTUP = ROOT / 'benchmarks/start.S'


def symbols(path):
    result = subprocess.check_output(
        [(os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'nm'), '-n', str(path)], text=True
    )
    return {p[2]: int(p[0], 16) for line in result.splitlines() if len(p := line.split()) == 3}


def build_program(layout, program, work):
    """Build a RAM image with counter snapshots using the SoC's ISA and ABI."""
    work.mkdir(parents=True, exist_ok=True)
    (work / 'common.h').write_text(HEADER.replace('@COMMON@', str(ROOT / 'benchmarks/common.h')))
    # Compile a copy so a quoted common.h include finds the counter macros first.
    (work / program.name).write_text(program.read_text())
    gcc = os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc'
    compiler = layout.software_target['compiler']
    execute(
        [
            gcc,
            '-march=' + compiler['march'],
            '-mabi=' + compiler['abi'],
            '-O2',
            '-ffreestanding',
            '-fno-builtin',
            '-fno-pic',
            '-fno-stack-protector',
            '-msmall-data-limit=0',
            '-fno-unwind-tables',
            '-fno-asynchronous-unwind-tables',
            '-mno-relax',
            '-nostdlib',
            '-nostartfiles',
            '-I',
            program.parent,
            '-I',
            layout.generated,
            '-I',
            ROOT / 'firmware/include',
            '-Wl,--no-relax',
            '-L',
            layout.generated,
            '-T',
            ROOT / 'benchmarks/link.ld',
            STARTUP,
            work / program.name,
            '-o',
            work / 'program.elf',
        ],
        work / 'assemble.log',
    )
    execute(
        [
            (os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'objcopy'),
            '-O',
            'binary',
            '--gap-fill=0',
            work / 'program.elf',
            work / 'program.bin',
        ],
        work / 'objcopy.log',
    )
    # Extend the binary across RAM to initialize BSS and emit one little-endian
    # 32-bit word per line for the bench loader.
    image = (work / 'program.bin').read_bytes().ljust(layout.memory['ram_bytes'], b'\0')
    if len(image) != layout.memory['ram_bytes']:
        raise RuntimeError('Image exceeds SRAM')
    (work / 'image.hex').write_text(
        ''.join(f'{w[0]:08x}\n' for w in struct.iter_unpack('<I', image))
    )
    return symbols(work / 'program.elf'), hashlib.sha256(image).hexdigest()


def benchmark_settings(layout):
    """Return slot 0's counter parameters and profile prefix from its core, or from a tile manifest that sets them."""
    source = layout.tiles[0] if getattr(layout, 'multitile', False) else layout
    core = getattr(source, 'core', {}).get('benchmark', {})
    tile = getattr(source, 'tile', {}).get('capabilities', {})
    return (tile.get('benchmark_parameters', core.get('parameters', {})),
            tile.get('benchmark_profile_prefix', core.get('profile_prefix')))


def build_model(layout, out, ram_latency=1, *, profile=False, cache_opt=False):
    """Build the RAM program case for one RAM latency in clock cycles."""
    model = out / f'model-lat{ram_latency}'
    model.mkdir(parents=True, exist_ok=True)
    bench = ROOT / 'testbench/soc/system_tb.sv'
    probe_flags, probe_inputs = cache_analysis.probe(layout, model / 'generated', cache_opt)
    sources = [
        *probe_inputs,
        *layout.files,
        *layout.manifests,
        layout.generated / 'tile_selection.vh',
        bench,
        Path(__file__),
        *sorted(bench.parent.glob("system_tb_*.svh")),
    ]
    # RAM_LAT is the requested RAM read latency after capture. The synchronous
    # RAM supports 1 through 16 cycles and uses one cycle for the suite.
    parameters = {
        **benchmark_settings(layout)[0],
        'RAM_LAT': ram_latency,
        'PERFORMANCE_PROFILE': int(profile),
    }
    overrides = [f'-G{name}={value}' for name, value in parameters.items()]
    # Overrides also affect elaboration, even when the source files match.
    fingerprint = build_fingerprint(sources) + json.dumps(parameters, sort_keys=True)
    identity = model / 'inputs.sha256'
    binary = model / 'simulate'
    if not binary.exists() or not identity.exists() or identity.read_text().strip() != fingerprint:
        identity.unlink(missing_ok=True)
        execute(
            [
                os.environ.get('VERILATOR', 'verilator'),
                '--binary',
                '--timing',
                '--assert',
                *MODEL_WARNINGS,
                '-Wno-WIDTH',
                '--timescale-override',  # 1 ns units and 1 ps precision
                '1ns/1ps',
                '--build-jobs',  # parallel C++ compile jobs (JOBS)
                str(verilator_jobs()),
                *compiler_flags(),
                *layout.verilator_flags(),
                *probe_flags,
                '--top-module',
                'system_tb',
                '-GPROGRAM=1',  # elaborate the RAM program case
                '-I' + str(bench.parent),
                *[f'-G{k}={v}' for k, v in layout.bench_parameters(bench).items()],
                *overrides,
                '--Mdir',
                model,
                '-o',
                'simulate',
                *[p for p in layout.files if p.suffix in ('.v', '.sv')],
                bench,
            ],
            model / 'build.log',
            timeout=900,  # wall-clock seconds for model compilation
            env=verilator_environment(),
        )
        if build_fingerprint(sources) + json.dumps(parameters, sort_keys=True) != fingerprint:
            raise RuntimeError('Inputs changed during build')
        identity.write_text(fingerprint + '\n')
    return binary


def run_suite(layout, args):
    if getattr(layout, 'external_memory', False):
        raise ValueError(
            f'{layout.config_path}: benchmark requires on-chip RAM; '
            'this SoC uses external memory (use make sim with APP= to run applications on external memory)'
        )
    primary = layout.tiles[0] if getattr(layout, 'multitile', False) else layout
    if primary.core['capabilities'].get('benchmark_counters') is not True:
        raise ValueError(
            f'{primary.core_path}: counter benchmarks require capabilities.benchmark_counters = true'
        )
    march = layout.software_target['compiler']['march']
    if 'zicsr' not in isa.implied_extensions(isa.parse(march)):
        raise ValueError(f'Counter benchmarks require Zicsr in the compiler ISA, got {march!r}')
    programs = benchmark_programs(args.program)
    out = args.output.resolve()
    out.mkdir(parents=True, exist_ok=True)
    store().bind(out)
    for program in programs:
        work = out / 'runs' / program.stem
        reset_case(work)
        performance.reset(work / 'profile')
    digest = layout.digest()
    profile_config = performance.configuration(layout, clock_hz=round(layout.target_clock_mhz * 1_000_000), ram_read_cycles=1) if args.profile else None
    binary = build_model(layout, out, profile=args.profile, cache_opt=args.cache_opt)
    profile_prefix = benchmark_settings(layout)[1]
    rows = []
    for program in programs:
        program = program.resolve()
        work = out / 'runs' / program.stem
        labels, image_hash = build_program(layout, program, work)

        profile_output = work / 'profile'
        dump = work / 'sample.hex'
        log = work / 'sample.log'
        execute(
            [
                binary,
                '+FINISH_ON_WFI',
                f'+IMAGE={work / "image.hex"}',
                f'+DUMP={dump}',
                f'+MAX_CYCLES={args.max_cycles}',
                f'+REGION_START={labels["benchmark_counter_start"]:x}',
                f'+REGION_END={labels["benchmark_counter_end"]:x}',
                *(performance.capture_args(profile_output, args.profile_trace, counters=True, cache_opt=args.cache_opt) if args.profile else []),
            ],
            log,
            timeout=180,  # wall-clock guard in addition to +MAX_CYCLES
        )
        memory = b''.join(struct.pack('<I', int(x, 16)) for x in dump.read_text().splitlines())

        def word(name):
            # ELF symbols are byte addresses and the dump starts at RAM base.
            return struct.unpack_from('<I', memory, labels[name] - layout.memory['ram_base'])[0]

        sample = {
            k: word('benchmark_' + k) for k in ['status', 'checksum', 'cycles', 'instructions']
        }
        # BENCHMARK_OK is written only after the workload checks its result.
        if sample['status'] != 0x600D600D or not sample['cycles'] or not sample['instructions']:
            raise RuntimeError(f'{program.stem} failed: {sample}')
        # The tile may declare a simulator log prefix for extra counters.
        # When present, its cycle count must agree with the firmware delta.
        profile = None
        if profile_prefix:
            profile = re.search(rf'^{re.escape(profile_prefix)} (.+)$', log.read_text(), re.MULTILINE)
        if profile:
            sample['profile'] = {k: int(v) for k, v in re.findall(r'(\w+)=(\d+)', profile[1])}
            if sample['profile']['cycles'] != sample['cycles']:
                raise RuntimeError('Profile window disagrees with native mcycle')
        ipc = sample['instructions'] / sample['cycles']
        if args.profile:
            workload = {'name': program.stem,
                        'source': str(program.relative_to(ROOT) if program.is_relative_to(ROOT) else program),
                        'source_sha256': performance.sha256(program),
                        'binary_sha256': performance.sha256(work / 'program.bin')}
            path = performance.publish(profile_output, config=profile_config, workload=workload,
                                       boundary={'mode': 'benchmark_counter',
                                                 'end_pc': hex(labels['benchmark_counter_end'])},
                                       trace_limit=args.profile_trace, cache_opt=args.cache_opt, expected_cycles=sample['cycles'])
            sample['performance_profile'] = str(path.relative_to(out))
        rows.append({'name': program.stem, 'image_sha256': image_hash, **sample, 'ipc': ipc})
        print(
            f"PASS {layout.name} {program.stem}: {sample['instructions']} instructions, {sample['cycles']} cycles, {ipc:.6f} IPC",
            flush=True,
        )

    if layout.digest() != digest:
        raise RuntimeError('RTL changed during measurement')
    result = {
        'configuration': layout.name,
        'rtl_sha256': digest,
        'measurement': 'firmware mcycle/minstret deltas; includes CSR/snapshot overhead; no retirement-trace comparison',
        'benchmarks': rows,
        'compiler': layout.software_target['compiler'],
    }
    if getattr(layout, 'multitile', False):
        result['tiles'] = layout.tile_records
    (out / 'results.json').write_text(json.dumps(result, indent=2) + '\n')
    return result
