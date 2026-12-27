#!/usr/bin/env python3
"""Compile C workloads, compare retirement and RAM with Spike and report region IPC.

Run: make benchmark <SoC manifest> [PROGRAM=FILE], or
     CONFIG=NAME python3 verification/benchmark.py [--program FILE ...]
Each workload brackets its measured region with benchmark_start/benchmark_end and
stores PASS_SIGNATURE at benchmark_status. Writes results.json, results.csv and
REPORT.md. Rejects a failed signature, a stream or RAM mismatch, invalid counts
and inputs that change during the run. A configuration without a retirement
stream, or --counters, uses minimal_benchmark.py's CSR-delta measurement instead."""

# The module docstring also supplies the command's help text. The default
# workloads are the benchmarks/*.c RAM programs selected by benchmark_programs.
# The runner compares every retirement with Spike and checks final RAM outside
# the ELF's .unchecked range. It gets the region's instruction count from the
# matched stream and its cycle count from the simulator.

import argparse
import csv
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from scripts.build import cache_analysis, dcache, performance
from scripts.build.layout import Layout
from program_io import (
    execute,
    build_fingerprint,
    prepare_program,
    reference_command,
    compare_memory,
    record_comparison,
    benchmark_programs,
)
from scripts.build.artifacts import (MODEL_WARNINGS, compiler_flags, session, finish_case, store, reset_case,
                                     verilator_environment, verilator_jobs)
from memory_model import MemoryModel
from stream_compare import compare_streams

LAYOUT = None
PASS_SIGNATURE = 0x600D600D  # BENCHMARK_OK from the workload's result check


def symbols(elf):
    nm = os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'nm'
    output = subprocess.check_output([nm, "-n", str(elf)], text=True)
    return {
        parts[2]: int(parts[0], 16)
        for line in output.splitlines()
        if len(parts := line.split()) == 3
    }


def build_model(output, *, profile=False, cache_opt=False):
    """Reuse the SoC program simulator while its build inputs match."""
    model = output / "model"
    model.mkdir(parents=True, exist_ok=True)
    binary = model / "simulate"
    harness = ROOT / "testbench/soc/system_tb.sv"
    probe_flags, probe_inputs = cache_analysis.probe(LAYOUT, model / 'generated', cache_opt)
    sources = [
        *probe_inputs,
        *LAYOUT.files,
        *LAYOUT.manifests,
        LAYOUT.generated / "tile_selection.vh",
        harness,
        Path(__file__),
        ROOT / "verification/program_io.py",
        ROOT / "scripts/build/layout.py",
        *sorted(harness.parent.glob("system_tb_*.svh")),
    ]
    fingerprint = build_fingerprint(sources)
    model_key = f"{fingerprint}:profile={int(profile)}"
    identity = model / "inputs.sha256"
    if not binary.exists() or not identity.exists() or identity.read_text().strip() != model_key:
        # Publish the build identity only after the compile and the input recheck.
        identity.unlink(missing_ok=True)
        execute(
            [
                os.environ.get("VERILATOR", "verilator"),
                "--binary",
                "--timing",
                "--assert",
                *MODEL_WARNINGS,
                "-Wno-WIDTH",
                "--timescale-override",  # 1 ns units and 1 ps precision
                "1ns/1ps",
                "--build-jobs",  # parallel C++ compile jobs (JOBS)
                str(verilator_jobs()),
                "--output-split-cfuncs",
                "2000",  # split model functions around 2,000 statements
                *compiler_flags(opt_fast="-O1"),
                *LAYOUT.verilator_flags(),
                *probe_flags,
                "--top-module",
                "system_tb",
                "-GPROGRAM=1",  # elaborate the RAM program case
                f"-GPERFORMANCE_PROFILE={int(profile)}",
                "-I" + str(harness.parent),
                "--Mdir",
                model,
                "-o",
                "simulate",
                *[p for p in LAYOUT.files if p.suffix in ('.sv', '.v')],
                harness,
            ],
            model / "build.log",
            timeout=900,  # wall-clock seconds for model compilation
            env=verilator_environment(),
        )
        if build_fingerprint(sources) != fingerprint:
            raise RuntimeError("Simulator inputs changed while compiling; rerun the benchmark")
        identity.write_text(model_key + "\n")
    return binary


def run_benchmark(program, output, binary, args, profile_config):
    """Count one region after checking the complete program run against Spike."""
    work = output / "runs" / program.stem
    work.mkdir(parents=True, exist_ok=True)
    prepare_program(program, work, layout=LAYOUT)
    labels = symbols(work / "program.elf")
    required = ("benchmark_start", "benchmark_end", "benchmark_status", "benchmark_checksum")
    if any(name not in labels for name in required):
        raise RuntimeError(f"Missing benchmark boundary/status symbols in {program}")
    if labels["benchmark_start"] == labels["benchmark_end"]:
        raise RuntimeError("Empty benchmark measurement region")
    harts = LAYOUT.config.get("num_tiles", 1)
    model = None
    if harts > 1:
        initial = b"".join(
            int(word, 16).to_bytes(4, "little")
            for word in (work / "image.hex").read_text().split()
        )
        model = MemoryModel(initial, LAYOUT.memory["ram_base"], harts)
    # Terminal WFI triggers cleanup so dirty cache lines reach the final RAM dump.
    profile_output = work / "profile"
    comparison = compare_streams(
        [
            binary,
            "+FINISH_ON_WFI",
            f"+IMAGE={work / 'image.hex'}",
            "+TRACE={trace}",
            f"+DUMP={work / 'rtl.hex'}",
            f"+METRICS={work / 'metrics.json'}",
            f"+MEASURE_START={labels['benchmark_start']:x}",
            f"+MEASURE_END={labels['benchmark_end']:x}",
            f"+MAX_CYCLES={args.max_cycles}",
            *(performance.capture_args(profile_output, args.profile_trace, cache_opt=args.cache_opt) if args.profile else []),
        ],
        reference_command(work, args.max_instructions, layout=LAYOUT, harts=harts, rtl_input=True),
        work,
        timeout=180,  # wall-clock seconds for both producers and the comparison
        max_instructions=args.max_instructions,
        region=(labels['benchmark_start'], labels['benchmark_end']),
        harts=harts,
        observer=model,
    )
    # Matching runs can still compute the wrong answer. Check the program's
    # pass word in both dumps, using its ELF byte address to index RAM words.
    expected_memory = [int(word, 16) for word in (work / "spike.hex").read_text().splitlines()]
    if (
        expected_memory[(labels["benchmark_status"] - LAYOUT.memory["ram_base"]) // 4]
        != PASS_SIGNATURE
    ):
        message = f"{program.stem}: independent workload correctness check failed in Spike"
        record_comparison(work, [message], memory_checked=False)
        raise RuntimeError(message)
    expected_instructions = comparison['region_instructions']
    try:
        errors = compare_memory(work / 'rtl.hex', work / 'spike.hex', work / 'spike.mask',
                                layout=LAYOUT, model=model)
    except RuntimeError as error:
        message = f"{program.stem}: {error}"
        record_comparison(work, [str(error)], memory_checked=False)
        raise RuntimeError(message) from error
    if errors:
        record_comparison(work, errors, memory_checked=False)
        raise RuntimeError(f"{program.stem}: " + "; ".join(errors))
    actual_memory = [int(word, 16) for word in (work / "rtl.hex").read_text().splitlines()]
    if (
        actual_memory[(labels["benchmark_status"] - LAYOUT.memory["ram_base"]) // 4]
        != PASS_SIGNATURE
    ):
        message = f"{program.stem}: RTL workload correctness signature failed"
        record_comparison(work, [message], memory_checked=True)
        raise RuntimeError(message)
    metrics = json.loads((work / "metrics.json").read_text())
    if metrics["region_instructions"] != expected_instructions or metrics["region_cycles"] <= 0:
        message = f"{program.stem}: invalid region counts"
        record_comparison(work, [message], memory_checked=True)
        raise RuntimeError(message)
    expected_retired = (comparison['matched_instructions_per_hart'][0] if harts > 1
                        else comparison['matched_instructions'])
    if metrics['retired_instructions'] != expected_retired:
        message = f'{program.stem}: retirement metric differs from checked stream'
        record_comparison(work, [message], memory_checked=True)
        raise RuntimeError(message)
    record_comparison(work, [], memory_checked=True)
    # The start PC contributes an instruction. The end PC closes the window
    # before it contributes one. Cycles include both retirement edges.
    metrics["region_ipc"] = expected_instructions / metrics["region_cycles"]
    print(
        f"PASS {program.stem}: {expected_instructions} instructions, {metrics['region_cycles']} cycles, "
        f"IPC {metrics['region_ipc']:.6f}; correctness, trace and unmasked RAM match",
        flush=True,
    )
    result = {
        "name": program.stem,
        "program": str(program.relative_to(ROOT) if program.is_relative_to(ROOT) else program),
        "program_sha256": hashlib.sha256(program.read_bytes()).hexdigest(),
        "checksum": actual_memory[(labels["benchmark_checksum"] - LAYOUT.memory["ram_base"]) // 4],
        **metrics,
    }
    if args.profile:
        workload = {'name': result['name'], 'source': result['program'],
                    'source_sha256': result['program_sha256'],
                    'binary_sha256': performance.sha256(work / 'program.bin')}
        path = performance.publish(profile_output, config=profile_config, workload=workload,
                                   boundary={'mode': 'benchmark_retirement',
                                             'end_pc': hex(labels['benchmark_end'])},
                                   trace_limit=args.profile_trace, cache_opt=args.cache_opt, expected_cycles=metrics['region_cycles'],
                                   expected_retiring=expected_instructions + 1)
        result['performance_profile'] = str(path.relative_to(output))
    finish_case(work, passed=True)  # keep metrics and drop successful RAM dumps
    return result


def main():
    global LAYOUT
    # Whole option names only, so ARGS cannot reach an option that Make owns through a prefix.
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--program", action="append", type=Path)
    parser.add_argument("--output", type=Path)
    # The RTL ceiling counts CPU cycles. The comparison ceiling counts
    # architectural events, including trap entries.
    parser.add_argument("--max-cycles", type=int)
    parser.add_argument("--max-instructions", type=int, default=5_000_000)
    parser.add_argument(
        "--counters", action="store_true", help="use the common minimal-system CSR counter runner"
    )
    parser.add_argument("--profile", action="store_true", help="measure hart 0 stall causes")
    parser.add_argument("--profile-trace", type=int, help="maximum profile cycles to trace")
    parser.add_argument("--cache-opt", action="store_true", help="include cache OPT statistics")
    args = parser.parse_args()
    performance.validate_options(args.profile, args.profile_trace, args.cache_opt)
    if (args.max_cycles is not None and args.max_cycles < 1) or args.max_instructions < 1:
        parser.error("limits must be positive")

    LAYOUT = Layout()
    if getattr(LAYOUT, "external_memory", False):
        raise ValueError(
            f"{LAYOUT.config_path}: benchmark requires on-chip RAM; "
            "this SoC uses external memory (use make sim with APP= to run applications on external memory)"
        )
    if args.profile:
        performance.require_probe(LAYOUT)
    args.max_cycles = dcache.cycle_limit(5_000_000, LAYOUT, explicit=args.max_cycles)
    if args.output is None:
        args.output = LAYOUT.verify_dir.parent / "benchmark"
    output = args.output.resolve()
    store().bind(output)
    output.mkdir(parents=True, exist_ok=True)
    # A failed run, or a counter run that writes only results.json, must not
    # leave a suite report from an earlier run.
    for name in ("results.json", "results.csv", "REPORT.md"):
        (output / name).unlink(missing_ok=True)
    # retirement_stream = false or ARGS=--counters selects the firmware
    # counter runner. Its IPC includes CSR snapshot overhead.
    if not LAYOUT.core['retirement_stream'] or args.counters:
        from minimal_benchmark import run_suite

        return run_suite(LAYOUT, args)

    digest = LAYOUT.digest()
    programs = benchmark_programs(args.program)
    for program in programs:
        work = output / 'runs' / program.stem
        work.mkdir(parents=True, exist_ok=True)
        reset_case(work)
        performance.reset(work / 'profile')
    profile_config = performance.configuration(LAYOUT, clock_hz=round(LAYOUT.target_clock_mhz * 1_000_000), ram_read_cycles=1) if args.profile else None
    binary = build_model(output, profile=args.profile, cache_opt=args.cache_opt)
    rows = [run_benchmark(p.resolve(), output, binary, args, profile_config) for p in programs]
    result = {"configuration": LAYOUT.name, "rtl_sha256": digest, "benchmarks": rows}
    result["isa"] = LAYOUT.isa
    result["extensions"] = LAYOUT.extensions
    if getattr(LAYOUT, "multitile", False):
        result["tiles"] = LAYOUT.tile_records
    if digest != LAYOUT.digest():
        raise RuntimeError("RTL/build inputs changed during measurement")
    # Weight each workload's IPC by its cycle count.
    result["suite_ipc"] = sum(r["region_instructions"] for r in rows) / sum(
        r["region_cycles"] for r in rows
    )
    (output / "results.json").write_text(json.dumps(result, indent=2) + "\n")
    with (output / "results.csv").open("w") as stream:
        writer = csv.writer(stream)
        writer.writerow(["benchmark", "instructions", "cycles", "ipc", "checksum"])
        for r in rows:
            writer.writerow(
                [
                    r["name"],
                    r["region_instructions"],
                    r["region_cycles"],
                    r["region_ipc"],
                    r["checksum"],
                ]
            )
    lines = [
        f"# Prism {LAYOUT.name} benchmarks",
        "",
        "| Benchmark | Instructions | Cycles | IPC |",
        "| --- | ---: | ---: | ---: |",
    ]
    lines += [
        f"| {r['name']} | {r['region_instructions']} | {r['region_cycles']} | {r['region_ipc']:.6f} |"
        for r in rows
    ]
    harts = LAYOUT.config.get("num_tiles", 1)
    if harts > 1:
        lines += [
            "",
            "Measured instructions, cycles and IPC are for hart 0; initialization and result "
            "validation are outside the measured region.",
            "Each workload passed its own result check, its retirement trace matched Spike across "
            "all harts, and its RAM outside `.unchecked` matched Spike under the RVWMO "
            "store-visibility check.",
        ]
    else:
        lines += [
            "",
            "Initialization and result validation are outside the measured region.",
            "Each workload passed its own result check, and its retirement trace and its RAM "
            "outside `.unchecked` matched Spike.",
        ]
    (output / "REPORT.md").write_text("\n".join(lines) + "\n")
    print(f"Results: {output / 'REPORT.md'}", flush=True)


if __name__ == "__main__":
    try:
        with session():
            main()
    except (OSError, RuntimeError, ValueError, subprocess.TimeoutExpired) as error:
        sys.exit(f"Benchmark failed: {error}")
