#!/usr/bin/env python3
"""Compile and run a manifest-selected SystemVerilog bench with Xsim or Verilator.

Run: make sim SOC.toml BENCH=FILE (the case runner prepares program inputs)
     python3 scripts/run_sv_test.py FILE.sv --config SOC.toml [--top MODULE] [--image HEX]
         [--parameter NAME=VALUE]... [--latency N] [--max-cycles N] [--num-harts N] [--gui]
Pass the SoC through --config or CONFIG. FILE is a bench or a module whose
<stem>_tb.sv bench is found in Layout's test directories. Compiles Layout's
sources plus the bench and writes stage logs to --output (default
build/<soc>/<isa>/verify/<stem>/unit). The simulator defaults to $SIMULATOR,
then verilator. A Verilator build goes through artifacts.compile_model into
the layout's verify/models/<top>-<hash>, one directory per distinct command,
so cases that elaborate alike share a model and its compile.log. Each
--parameter overrides an overridable parameter of the top; Verilator
elaboration rejects any other name, so an Xsim run with --parameter first runs
a Verilator lint preflight. A run fails on a tool error, a Fatal:/Error:/ERROR:
line in a stage log, or a FAIL/FAILED marker in simulation output. An image
selects PROGRAM=1 on dual-mode tops; without an image those tops run their
directed cases. system_tb CASE="coherent_program" builds the configured boot
service for its 100-MHz CPU/peripheral clocks into the layout's
verify/boot_rom_100mhz."""
import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from scripts.build.layout import Layout
from scripts.build import dcache
from scripts.build.bench_cases import bench_instantiates
from scripts.build.objects import Bench, simulation_bench
from scripts.build.artifacts import (compile_model, compiler_flags, execute, model_directory, session, store,
                                     verilator_jobs)

ROOT = Path(__file__).resolve().parents[1]


def arguments(argv=None, *, layout=None):
    """Parse and validate the command line.

    Runs before the artifact session, so a rejected option reports at once
    instead of waiting for another runner's store lock."""
    # Whole option names only, so ARGS cannot reach an option that Make owns through a prefix.
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("file", type=Path)
    parser.add_argument("--config", help="SoC manifest path or name. Defaults to CONFIG.")
    parser.add_argument("--description", type=Path, help="bench manifest for this source")
    parser.add_argument("--top", help="testbench module when its name differs from the filename")
    parser.add_argument("--output", type=Path)
    parser.add_argument("--image", type=Path)
    parser.add_argument("--latency", type=int)
    parser.add_argument("--max-cycles", type=int)
    parser.add_argument("--timeout", type=int, default=180,
                        help="host seconds allowed for each compile or simulation stage")
    parser.add_argument("--num-harts", type=int, default=1)
    parser.add_argument("--parameter", action="append", default=[], metavar="NAME=VALUE")
    parser.add_argument("--no-finish-on-wfi", action="store_true", help="use only explicit WFI completion plusargs")
    parser.add_argument("--plusarg", action="append", default=[], help="runtime NAME or NAME=VALUE")
    parser.add_argument("--require-pass", action="store_true", help="require the bench's PASS marker")
    parser.add_argument("--finish-on-wfi", action="store_true",
                        help="complete after WFI with mie clear and cache cleanup")
    parser.add_argument("--gui", action="store_true", help="open the compiled snapshot in Xsim")
    parser.add_argument("--simulator", choices=("xsim", "verilator"),
                        default=os.environ.get("SIMULATOR", "verilator"))
    args = parser.parse_args(argv)
    if ((args.latency is not None and args.latency < 1) or
            (args.max_cycles is not None and args.max_cycles < 1) or
            args.num_harts < 1 or args.timeout < 1):
        parser.error("latency, max-cycles, num-harts, and timeout must be positive")
    if args.file.suffix != ".sv":
        parser.error("select a .sv file")
    try:
        layout = layout if layout is not None else Layout(args.config)
        candidate = layout.resolve(args.file)
    except ValueError as error:
        parser.error(str(error))
    args.layout = layout
    args.max_cycles = dcache.cycle_limit(50000, layout, explicit=args.max_cycles)
    name = candidate.stem.removesuffix("_tb")
    if candidate.stem.endswith("_tb") or args.top:
        bench = candidate.resolve()
    else:
        bench = layout.bench(f"{name}_tb.sv")
    top = args.top or bench.stem
    if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", top):
        parser.error("top must be a module identifier")
    try:
        if args.top and args.description is None and not bench.with_suffix('.toml').is_file():
            description = Bench(bench, top=args.top)
        else:
            description = simulation_bench(args.description or bench, layout)
    except ValueError as error:
        parser.error(str(error))
    if description.source != bench:
        parser.error("--description must describe the selected source")
    if args.top is None:
        top = description.top
    args.description = description
    if args.latency is not None and not description.runner.get('accepts_latency'):
        parser.error("--latency requires runner.accepts_latency in the bench manifest")
    if args.latency is None:
        args.latency = description.memory_latency or 2
    if args.image is not None and not args.image.is_file():
        parser.error("--image must name an existing program image")
    has_case_image = any('image' in case for case in description.cases)
    if args.image is not None and not (description.runner.get('program') or has_case_image):
        parser.error(f"{top} takes no program image")
    overrides = {}
    for parameter in args.parameter:
        if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*=.+", parameter):
            parser.error("parameters must be NAME=VALUE")
        key, value = parameter.split("=", 1)
        if key == "NUM_HARTS" and value != "1":
            parser.error("NUM_HARTS comes from the SoC; direct runner calls use --num-harts")
        overrides[key] = value
    if args.gui and args.simulator == "verilator":
        parser.error("GUI requires Xsim")
    return args, bench, top, name, overrides


def design(layout, description, *, system_program):
    """Return the bench's design sources, helper benches and include directories.

    system_program marks a system_tb run of a RAM image; its program harness
    includes verification/ helpers that directed system cases leave out."""
    bench = description.source
    top = description.top
    sources = sorted((p for p in layout.files if p.suffix in (".sv", ".v")), key=lambda p: p.name)
    # Add the MMIO model only when the selected bench instantiates it.
    helpers = ([layout.bench("mmio_device_model.sv")]
               if bench_instantiates(bench, "mmio_device_model") else [])
    helpers.extend(description.runner.get('helpers', []))
    # Verilator searches include directories for unresolved module names even
    # inside inactive generate branches. Directed system cases select helpers explicitly.
    includes = ([ROOT / "verification"]
                if top != "system_tb" or system_program else [])
    includes = list(dict.fromkeys([
        bench.parent, *includes,
        *(directory for directory in layout.test_dirs
          if directory != ROOT / "verification" or top != "system_tb" or system_program)]))
    return sources, helpers, includes


def case_defines(top, parameters):
    """Return the macros that select a system_tb case's fixture before elaboration.

    parameters holds the top's elaboration values as SystemVerilog text."""
    if top != "system_tb":
        return []
    system_case = parameters.get("CASE", '""').strip('"')
    defines = []
    # Exclude the fixed two-hart fixture's private hierarchy before elaboration;
    # some simulators resolve its tile_1 references even in an inactive branch.
    if system_case == "coherent_program" and str(parameters.get("CHECK_FIXTURE", "1")) == "0":
        defines.append("+define+PRISM_SYSTEM_WORKLOAD")
    if system_case == "assembly_trap":
        defines.append("+define+PRISM_SYSTEM_TRAP")
    if system_case == "boot_hart":
        defines.append("+define+PRISM_SYSTEM_BOOT_HART")
    return defines


def boot_rom(layout):
    """Build the configured boot service for system_tb's 100-MHz CPU and
    peripheral clocks into the layout's verify/boot_rom_100mhz; return it.

    One ROM path per layout lets every coherent program case share a model."""
    from scripts.firmware import build
    rom = layout.verify_dir / 'boot_rom_100mhz'
    build('loader', rom, selected_layout=layout, clock_hz=100_000_000, peripheral_hz=100_000_000)
    return rom


def verilator_design(layout, bench, top, parameters, includes, *, defines=(), output=None):
    """Return Verilator options shared by simulation, lint preflight and cached program models."""
    return [*layout.verilator_flags(), *defines, *(["-I" + str(output)] if output is not None else []),
            *['-I' + str(directory) for directory in dict.fromkeys([bench.parent, *includes])],
            '--top-module', top, *[f'-G{k}={v}' for k, v in sorted(parameters.items())]]


def run(args, bench, top, name, overrides):
    """Build and simulate a validated selection; the caller holds the artifact session."""
    layout = args.layout
    description = args.description
    runner = description.runner
    out = (args.output or layout.verify_dir / name / "unit").resolve()
    store().bind(out)
    out.mkdir(parents=True, exist_ok=True)
    def cleanup_scratch():
        for name in ('xsim.dir', '.Xil'):
            shutil.rmtree(out / name, ignore_errors=True)
        for p in out.glob('*.wdb'):
            p.unlink()
    if not args.gui:
        cleanup_scratch()
    for artifact in ("rtl.csv", "rtl.hex", "comparison.txt", "REPORT.md"):
        (out / artifact).unlink(missing_ok=True)
    # Resolve repository-relative fixture paths from the isolated simulation directory.
    for fixture_root in ("build", "verification"):
        if not (out / fixture_root).exists():
            (out / fixture_root).symlink_to(ROOT / fixture_root, target_is_directory=True)
    parameters = layout.bench_parameters(bench)
    dual_mode = bool(runner.get('program'))
    if top == "system_tb":
        parameters["NUM_HARTS"] = str(args.num_harts)
    parameters.update(description.parameters)
    parameters.update(overrides)
    if dual_mode:
        parameters["PROGRAM"] = str(int(args.image is not None))
    system_case = parameters.get("CASE", '""').strip('"')
    workload_define = case_defines(top, parameters)
    if top == "system_tb" and system_case == "coherent_program":
        parameters['BOOT_ROM_INIT_FILE'] = '"' + str(boot_rom(layout) / 'boot_rom.mem') + '"'
    system_program = top == "system_tb" and args.image is not None and system_case in ("", "program")
    application = top == "system_tb" and system_case in ("application", "uart_loader", "boot_hart")
    if application:
        from scripts.sim_app import prepare_instance
        loops = ({'gpio_in': ('gpio_out', 'gpio_oe'), 'spi_miso': ('spi_mosi',)}
                 if parameters.get('APP_LOOPBACK', '0') == '1' else None)
        parameters.update(prepare_instance(layout, out, loopbacks=loops))
        workload_define += ['+define+PRISM_SYSTEM_APP']
    sources, helpers, verification_includes = design(layout, description, system_program=system_program)
    compile_cmd = [os.environ.get("XVLOG", "xvlog"), "-sv", *layout.xsim_flags(), *workload_define, "-i", str(out),
                   *[arg for directory in verification_includes for arg in ("-i", str(directory))],
                   *map(str, sources + helpers + [bench])]
    elaborate_cmd = [os.environ.get("XELAB", "xelab"), "-debug", "typical", "--timescale", "1ns/1ps",
                     top, "-s", f"{top}_snapshot"]
    for key, value in parameters.items():
        elaborate_cmd += ["-generic_top", f"{key}={value}"]
    simulate_cmd = [os.environ.get("XSIM", "xsim"), f"{top}_snapshot", "-gui" if args.gui else "-R"]
    plusargs = ['+' + value.removeprefix('+') for value in getattr(args, 'plusarg', [])]
    for value in plusargs:
        simulate_cmd += ["-testplusarg", value[1:]]
    if args.image:
        options = [f"IMAGE={args.image.resolve()}", "TRACE=/dev/null", f"DUMP={out / 'rtl.hex'}",
                   f"MAX_CYCLES={args.max_cycles}"]
        if runner.get('cache_dump'):
            options.append(f"CACHE_DUMP={out / 'caches.csv'}")
        if runner.get('accepts_latency'):
            options.append(f"LATENCY={args.latency}")
        for option in options:
            simulate_cmd += ["-testplusarg", option]
            plusargs.append('+' + option)
    if not args.no_finish_on_wfi and (args.finish_on_wfi or runner.get('finish_on_wfi')):
        simulate_cmd += ["-testplusarg", "FINISH_ON_WFI"]
        plusargs.append("+FINISH_ON_WFI")
    stages = [("compile", compile_cmd), ("elaborate", elaborate_cmd), ("simulate", simulate_cmd)]
    # Keep plusargs and elaboration parameters equivalent across simulator paths.
    verilator = os.environ.get('VERILATOR', 'verilator')
    # Only application cases include a file generated into the case directory.
    verilator_options = verilator_design(layout, bench, top, parameters, verification_includes,
                                         defines=workload_define, output=out if application else None)
    if args.simulator == 'verilator':
        compile_cmd = [verilator, '--binary', '--timing', '--assert',
                       '-Wno-fatal', '-Wno-WIDTH', '--timescale-override', '1ns/1ps',
                       '--build-jobs', str(verilator_jobs()), *compiler_flags(), *verilator_options,
                       '-o', 'simulate', *map(str, sources + helpers + [bench])]
        model = model_directory(layout.verify_dir, top, compile_cmd)
        compile_cmd += ['--Mdir', str(model)]
        stages = [('compile', compile_cmd), ('simulate', [str(model / 'simulate'), *plusargs])]
    elif args.parameter:
        # Xsim applies an override to a localparam. Verilator lint rejects that and
        # any other name the top does not declare as overridable, so it runs first;
        # its warnings stay nonfatal, as in Verilator simulation.
        preflight_cmd = [verilator, '--lint-only', '--timing', '--assert',
                         '-Wno-fatal', '-Wno-WIDTH', '--timescale-override', '1ns/1ps',
                         *verilator_options, *map(str, sources + helpers + [bench])]
        stages.insert(0, ('preflight', preflight_cmd))
    shown = bench.relative_to(ROOT) if bench.is_relative_to(ROOT) else bench
    for stage, command in stages:
        print(f"{stage}: {shown}", flush=True)
        log = out / f'{stage}.log'
        result = None
        try:
            if args.simulator == 'verilator' and stage == 'compile':
                store().bind(model, generated=True)
                log = model / 'compile.log'
                # A reused model's compile.log meets the same text check as a fresh build's.
                compile_model(command, log, timeout=args.timeout)
            else:
                result = execute(command, log, cwd=out, timeout=args.timeout)
            failed = False
        except RuntimeError:
            failed = True
        output = log.read_text()
        if stage == 'simulate' or failed:
            print(output)
        failed = failed or re.search(r"(?m)^(?:Fatal:|Error:|ERROR:)", output)
        if stage == "simulate" and not args.gui:
            # Textual failure markers also fail benches that exit successfully.
            failed = failed or (result is not None and result.error_seen)
            if getattr(args, 'require_pass', False):
                failed = failed or not re.search(r"\bPASS\b", output)
            if 'report' in runner:
                report = runner['report']
                failed = failed or report['required_text'] not in output
                rows = [line for line in output.splitlines() if line.startswith(report['line_prefix'])]
                (out / "REPORT.md").write_text(f"# {report['title']}\n\n```text\n" + "\n".join(rows) + "\n```\n")
        if failed:
            print(f"FAILED: {stage}; see {log}")
            return 1
    print(f"RTL simulation completed. Artifacts: {out}")
    if not args.gui:
        cleanup_scratch()
    return 0


def main(*, layout=None):
    selection = arguments(layout=layout)
    args = selection[0]
    with session([args.output or args.layout.verify_dir]):
        return run(*selection)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, subprocess.TimeoutExpired) as error:
        sys.exit(str(error))
