#!/usr/bin/env python3
"""Gate-level simulation of a simulation wrapper or a core-scope bench.

workflow.py calls run() for the SoC's simulation records or a boundary
workload. CONFIG names the same SoC for the synthesis Tcl callbacks. For
each supported case:

1. prepares the program image using the simulation record's build inputs;
2. synthesizes the scope out of context, optionally constrains and places/routes
   it across EFFORT's strategies (scripts/build/implementation.py), and exports
   the netlist. With TOOLCHAIN=vivado (default), scripts/vivado/{synthesize,
   gate_level,implement_checkpoint}.tcl write a post-route timing netlist and
   SDF (NETLIST=timing), a post-route functional netlist (NETLIST=routed), or a
   post-synthesis functional netlist (NETLIST=functional). With TOOLCHAIN=quartus,
   scripts/quartus/{synthesize,implement,gate_level}.tcl write a post-route
   (NETLIST=routed) or post-synthesis (NETLIST=functional) Verilog netlist
   without SDF. Core and tile scopes share make synth's directory for the same
   GOAL. The SoC implementation resets into RAM and the fixture loads it
   through the debug port;
3. runs the bench three times in Xsim (Vivado) or Questa with the precompiled
   Altera libraries (Quartus): a reference run of the simulation view with
   +FINISH_ON_WFI that measures the halt cycle (skipped with --cycles), then
   the SYNTHESIS view of the RTL and the netlist for that many cycles;
4. compares the two cycle-by-cycle traces of the wrapper outputs and the final
   memory images.

Timing mode requires the entire same-cycle path inside the netlist. Select
routed or functional mode for a core bench with a same_cycle boundary.

A scope passes when (in timing mode) routed setup and hold slack are
non-negative, Xsim reports a successful SDF annotation, the traces and memory
images match (an x/z nibble in the RTL is a don't-care; one in the netlist where
the RTL is known is a mismatch), and the netlist run reports no timing-check
violations. Each case writes gate_level.json
and REPORT.md. Rerunning with the same output reuses unchanged implementations.
"""
import argparse
from contextlib import nullcontext
import gzip
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import zlib

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from scripts.build import implementation
from scripts.build.implementation import digest, run_logged
from scripts.build import bench_cases, dcache, memory_primitives, simulators
from scripts.build.soc import gls_peripheral_outputs
from scripts.build.toolchains import executable_identity, quartus

BENCHES = ROOT / "verification/gate_level"
SUPPORT = [BENCHES / "gate_level_harness.sv", BENCHES / "gate_level_memory.sv"]
DEFAULT_PROGRAMS = {"soc": ROOT / "verification/programs/gate_level_soc.c",
                    "tile": ROOT / "verification/programs/gate_level.S",
                    "core": ROOT / "verification/programs/gate_level.S"}
# Use slow-corner delays and each cell's SDF PATHPULSE limits; interconnect
# transitions retain transport semantics without pulse rejection.
TIMING_ELABORATION = ["--maxdelay", "-transport_int_delays", "-pulse_int_r", "0", "-pulse_int_e", "0"]
# A synchronizer's first-stage input path is untimed, so a crossing can shift
# peripheral-domain output by whole peripheral events (a baud interval, for
# example). Successive changes must keep their spacing within this many CPU
# cycles.
PERIPHERAL_SKEW = 4
TIMING_CHECK = re.compile(r"Timing violation|\$(setuphold|setup|hold|recrem|recovery|removal|width|period|skew)\b",
                          re.IGNORECASE)
MAX_REPORTED = 20


def tool(name, default):
    return os.environ.get(name, default)


def scope_plan(layout, scope):
    """Bench, sources and boundary profile for one scope of the selected SoC."""
    if scope in ("soc", "tile"):
        top = layout.synthesis_top(scope) + "_tb"
        peripheral_ports = layout.assembly["peripheral_ports"] if scope == "soc" else {}
        _, _, peripheral_nibbles = gls_peripheral_outputs(peripheral_ports)
        return {"bench": BENCHES / f"{top}.sv", "top": top,
                "support": [], "profile": "registered",
                "peripheral_ports": list(peripheral_ports),
                "peripheral_outputs": [name for name, info in peripheral_ports.items()
                                       if info.get("direction") == "output"],
                "peripheral_nibbles": peripheral_nibbles,
                "wrapper": layout.synthesis_top(scope), "rtl": layout.synthesis_sources(scope)}
    if scope != "core":
        raise ValueError(f"Unknown gate-level scope {scope}")
    entry = layout.core.get("entrypoints", {}).get("core_gate_level")
    if entry is None:
        raise ValueError(f"{layout.core_path}: core-scope gate-level simulation requires an "
                         "entrypoints.core_gate_level bench (see docs/manifests.md)")
    profile = entry.get("boundary", "registered")
    if profile not in ("registered", "same_cycle"):
        raise ValueError(f"{layout.core_path}: core_gate_level boundary must be registered or same_cycle")
    files = [(layout.core_root / name).resolve() for name in entry["files"]]
    benches = [path for path in files if path.stem == entry["top"]]
    if len(benches) != 1:
        raise ValueError(f"{layout.core_path}: core_gate_level files must include {entry['top']}.sv")
    from scripts.build.tiles import sources as cache_sources
    return {"bench": benches[0], "top": entry["top"], "profile": profile, "peripheral_ports": [],
            "support": [path for path in files if path != benches[0]] + cache_sources(layout),
            "wrapper": layout.synthesis_top("core"), "rtl": layout.synthesis_sources("core")}


def require_timing_netlist(layout, scope, label):
    if scope_plan(layout, scope)["profile"] == "same_cycle":
        raise ValueError(f"gls: {label} has no continuous timing netlist across its same-cycle boundary. "
                         "Use NETLIST=routed for this bench or run NETLIST=timing at the tile or SoC boundary.")


def program_kind(scope, program):
    if scope == "soc" and program.suffix != ".c":
        raise ValueError("SoC-scope programs are RAM-linked C (.c); assembly runs at tile or core scope")
    if scope != "soc" and program.suffix == ".c":
        raise ValueError("Tile- and core-scope programs are RAM-linked assembly; RAM-linked C runs at SoC scope")


def selected_cases(layout, selector, case_name, program):
    """Use the simulation inventory, case names and program compiler inputs."""
    from scripts.build.component_tests import soc_targets
    from scripts.build.objects import simulation_bench

    if program is not None:
        bench = (bench_cases.default_program_bench(layout, program, verb='gls') if selector is None else
                 simulation_bench(selector, layout))
        if bench.runner.get('gls_scope') and bench.runner.get('program'):
            case = bench_cases.ad_hoc_program(bench, program, {})
        else:
            case = {'name': program.stem}
        yield bench.top, bench, case
        return

    description = simulation_bench(selector, layout) if selector and selector.suffix == '.toml' else None
    if description is not None:
        selector = description.source
    targets = list(soc_targets(layout, description=description))
    if selector is not None and not any(bench_cases.matches_bench(target, selector) for target in targets):
        bench = description or simulation_bench(selector, layout)
        targets.append(bench_cases.layout_target(bench, layout))
        selector = bench.source
    if selector is not None or case_name is not None:
        targets = [bench_cases.find_target(targets, selector, case_name, verb='gls')]
    for target in targets:
        names = (case_name,) if case_name is not None else target.cases
        bench = description if description and description.source == target.source else simulation_bench(target.source, layout)
        if not bench.runner.get('gls_scope'):
            for name in names or (None,):
                yield target.name, None, {'name': name} if name is not None else None
            continue
        records = {record['name']: record for record in bench.cases}
        for name in names or (None,):
            yield target.name, bench, records.get(name)


def skip_reason(layout, name, bench, case):
    scope = bench.runner.get('gls_scope') if bench is not None else None
    if scope == 'soc' and getattr(layout, 'external_memory', False):
        return 'the SoC netlist fixture requires a physical RAM debug port'
    if scope is None:
        return 'the bench has no netlist view'
    if getattr(layout, 'multitile', False) and scope != 'soc':
        return f'the {scope} netlist view requires a scalar SoC; use BOUNDARY=soc or a scalar SoC'
    if scope not in available_scopes(layout):
        return f'the selected core supplies no {scope} netlist bench'
    if case is None or not bench_cases.program_record(bench, case):
        return 'the netlist view runs RAM program fixtures'
    programs = case.get('programs', [])
    if len(programs) != 1 or programs[0].get('kind', 'ram') != 'ram' or 'image' in case:
        return 'the netlist view requires one runner-built RAM program'
    if bench.parameters or case.get('parameters') or case.get('memory'):
        return 'the netlist view uses the installed hardware and fixed bench parameters'
    if set(case.get('plusargs', [])) - {'FINISH_ON_WFI'}:
        return 'the netlist fixture has no support for the case-specific plusargs'


def slack(summary):
    text = summary.read_text()
    values = {}
    for kind in ("setup", "hold"):
        match = re.search(rf"Worst {kind} slack: (-?[0-9.]+) ns", text)
        if match is None:
            raise RuntimeError(f"{summary}: no worst {kind} slack")
        values[kind] = float(match.group(1))
    return values


def netlist_artifact(directory, name):
    compressed = directory / (name + ".gz")
    return compressed if compressed.is_file() else directory / name


def netlist_checksum(directory, mode, *, validate_compressed=False):
    names = ("netlist.v", "netlist.sdf") if mode == "timing" else ("netlist.v",)
    files = [netlist_artifact(directory, name) for name in names]
    try:
        if validate_compressed:
            # Older records have no checksum. Read each gzip trailer before trusting it.
            for path in files:
                if path.suffix == ".gz":
                    with gzip.open(path, "rb") as archive:
                        while archive.read(256 * 1024):
                            pass
        return digest(files, {})
    except (OSError, EOFError, zlib.error):
        return None


def write_implementation(stamp, result, netlist_dir, mode):
    checksum = netlist_checksum(netlist_dir, mode)
    if checksum is None:
        raise RuntimeError(f"Missing {mode} netlist artifacts in {netlist_dir}")
    result.update(netlist=str(netlist_artifact(netlist_dir, "netlist.v")),
                  netlist_mode=mode, netlist_checksum=checksum)
    staged = stamp.with_suffix(".json.tmp")
    staged.write_text(json.dumps(result, indent=2) + "\n")
    staged.replace(stamp)
    return result


def reuse_implementation(work, stamp, key, netlist_dir, netlist_mode, reexport,
                         *, checkpoint_ready=lambda path: path.is_file()):
    """Return a matching saved implementation, re-exporting from its checkpoint if netlist files changed."""
    try:
        result = json.loads(stamp.read_text())
    except (OSError, ValueError):
        return None
    if not (isinstance(result, dict) and result.get("key") == key and isinstance(result.get("checkpoint"), str)):
        return None
    checkpoint = Path(result["checkpoint"])
    netlist = netlist_artifact(netlist_dir, "netlist.v")
    if result.get("netlist_mode") == netlist_mode:
        expected = result.get("netlist_checksum")
        checksum = netlist_checksum(netlist_dir, netlist_mode, validate_compressed=expected is None)
        if checksum is not None and expected in (None, checksum):
            print(f"Reusing implementation in {work}", flush=True)
            if expected is None or result.get("netlist") != str(netlist):
                write_implementation(stamp, result, netlist_dir, netlist_mode)
            return result
    if checkpoint_ready(checkpoint):
        print(f"Reusing checkpoint in {work}", flush=True)
        stamp.unlink()
        reexport(checkpoint)
        return write_implementation(stamp, result, netlist_dir, netlist_mode)
    return None


def implement_quartus(layout, scope, plan, args, work):
    """Synthesize, optionally place/route, and export a Quartus gate-level netlist; reuse when unchanged."""
    quartus.sim_libraries(args.family)
    work.mkdir(parents=True, exist_ok=True)
    netlist_dir = work / "netlist"
    tool_identity = executable_identity(quartus.quartus_sh(), "--version")
    key = digest([*layout.files, *layout.manifests, *plan["rtl"], *args.architecture.inputs(),
                  Path(quartus.__file__), quartus.PROJECT_SCRIPT, quartus.SYNTHESIS_SCRIPT, quartus.CDC_SDC,
                  quartus.IMPLEMENT_SCRIPT, quartus.TIMING_REPORT_SCRIPT, quartus.GATE_LEVEL_SCRIPT, quartus.STRATEGIES],
                 {"toolchain": "quartus", "scope": scope, "routed": args.mode != "functional",
                  "cpu_mhz": args.cpu_mhz, "part": args.part, "family": args.family,
                  "profile": plan["profile"], "peripheral": plan["peripheral_ports"], "wrapper": plan["wrapper"],
                  "tool": tool_identity, "threads": args.threads, "goal": args.goal, "effort": args.effort})
    stamp = work / "implementation.json"
    snapshot = "final" if args.mode == "routed" else "synthesized"
    synthesis = work / "synthesis" if scope == "soc" else layout.build_root / "synth" / scope / "quartus"

    def reexport(checkpoint):
        lock = (implementation.directory_lock(synthesis)
                if scope != "soc" and checkpoint.parent == synthesis else nullcontext())
        with lock:
            quartus.export_netlist(checkpoint.parent, netlist_dir, snapshot, run=run_logged)

    reused = reuse_implementation(
        work, stamp, key, netlist_dir, "functional", reexport,
        checkpoint_ready=lambda path: path.is_file() and (path.parent / "qdb").is_dir())
    if reused is not None:
        return reused
    stamp.unlink(missing_ok=True)
    generics = [f"RESET_PC=32'h{layout.memory['ram_base']:08x}"] if scope == "soc" else []
    shared = nullcontext() if scope == "soc" else implementation.directory_lock(synthesis)
    with shared:
        synthesized = quartus.soc_synthesis(
            layout, scope, synthesis, part=args.part, family=args.family, architecture=args.architecture,
            cpu_mhz=args.cpu_mhz, threads=args.threads, goal=args.goal, run=run_logged, generics=generics)
        result = {"key": key, "synthesis": str(synthesis), "tool": tool_identity, "toolchain": "quartus"}
        checkpoint = synthesis / quartus.SYNTHESIS_REPORT
        if args.mode == "routed":
            route = work / "route"
            route.mkdir(exist_ok=True)
            boundary_sdc = quartus.write_gls_boundary_sdc(
                route / "gate_level_boundary.sdc", args.cpu_mhz, plan["profile"],
                plan["peripheral_ports"], plan.get("peripheral_outputs", ()))
            kept = quartus.soc_route(
                synthesis, route, synthesis_key=synthesized["key"], threads=args.threads,
                effort=args.effort, run=run_logged, criterion="all", extra_sdc=boundary_sdc)
            checkpoint = Path(kept["directory"]) / quartus.FIT_REPORT
            result.update(route=str(route), strategy=kept["strategy"], slack=slack(route / "summary.txt"))
        quartus.export_netlist(checkpoint.parent, netlist_dir, snapshot, run=run_logged)
    result["checkpoint"] = str(checkpoint)
    return write_implementation(stamp, result, netlist_dir, "functional")


def implement(layout, scope, plan, args, work):
    """Synthesize, constrain, place/route and export the netlist; reuse when unchanged."""
    if getattr(args, "toolchain", "vivado") == "quartus":
        return implement_quartus(layout, scope, plan, args, work)
    vivado = tool("VIVADO", "vivado")
    # Core and tile netlists live in the shared synth directory, so nothing
    # else creates this scope's implementation directory.
    work.mkdir(parents=True, exist_ok=True)
    netlist_dir = work / "netlist"
    tool_identity = implementation.vivado_identity(vivado)
    key = digest([*layout.files, *layout.manifests, *plan["rtl"], *args.architecture.inputs(),
                  ROOT / "scripts/vivado/gate_level.tcl",
                  ROOT / "scripts/vivado/implement_checkpoint.tcl", ROOT / "scripts/vivado/strategy_steps.tcl",
                  implementation.TABLE, *implementation.SYNTHESIS_SCRIPTS],
                 {"scope": scope, "routed": args.mode != "functional", "cpu_mhz": args.cpu_mhz, "part": args.part,
                  "profile": plan["profile"], "peripheral": plan["peripheral_ports"], "wrapper": plan["wrapper"],
                  'tool': tool_identity, 'threads': args.threads, 'goal': args.goal, 'effort': args.effort})
    stamp = work / "implementation.json"
    netlist_mode = "timing" if args.mode == "timing" else "functional"
    reused = reuse_implementation(
        work, stamp, key, netlist_dir, netlist_mode,
        lambda checkpoint: export_netlist(vivado, checkpoint, netlist_dir, plan["wrapper"], netlist_mode))
    if reused is not None:
        if "route" in reused and Path(reused["checkpoint"]).is_file():
            (Path(reused["route"]) / "gate_level_constrained.dcp").unlink(missing_ok=True)
        return reused
    stamp.unlink(missing_ok=True)
    generics = []
    if scope == "soc":
        generics = [f"RESET_PC=32'h{layout.memory['ram_base']:08x}"]
        synthesis = work / "synthesis"
        shared = nullcontext()
    else:
        synthesis = layout.build_root / "synth" / scope
        shared = implementation.directory_lock(synthesis)

    with shared:
        synthesized = implementation.soc_synthesis(
            layout, scope, synthesis, part=args.part, architecture=args.architecture, cpu_mhz=args.cpu_mhz,
            threads=args.threads, goal=args.goal, run=run_logged, generics=generics, vivado=vivado)
    result = {"key": key, "synthesis": str(synthesis), 'tool': tool_identity}
    if synthesized["audit_failure"]:
        # The SoC cache-boundary audit runs after the checkpoint is written and
        # reports structure, not netlist behavior; record it and continue.
        result["synthesis_audit"] = f"failed: {synthesized['audit_failure']}"
        print(f"Warning: synthesis audit {result['synthesis_audit']}", flush=True)
    checkpoint = synthesis / "post_synth.dcp"
    if args.mode in ("timing", "routed"):
        route = work / "route"
        route.mkdir(exist_ok=True)
        constrained = route / "gate_level_constrained.dcp"
        run_logged([vivado, "-mode", "batch", "-notrace", "-nojournal", "-log", "constrain.log",
             "-source", ROOT / "scripts/vivado/gate_level.tcl", "-tclargs", "constrain",
             checkpoint, constrained, plan["profile"], " ".join(plan["peripheral_ports"])],
            cwd=route, log=route / "constrain.out", check=True)

        script = ROOT / "scripts/vivado/implement_checkpoint.tcl"

        def command(target, strategy):
            return [vivado, "-mode", "batch", "-notrace", "-log", "vivado.log", "-journal", "vivado.jou",
                    "-source", script, "-tclargs", constrained, target, args.threads, strategy]
        kept = implementation.implement(
            route, args.effort, "all", command, run=run_logged,
            inputs=[constrained, script, ROOT / "scripts/vivado/strategy_steps.tcl"],
            settings={"synthesis": synthesized["key"], "tool": tool_identity,
                      "resume_routed": os.environ.get("PRISM_RESUME_ROUTED")})
        checkpoint = route / "post_route.dcp"
        result.update(route=str(route), strategy=kept["strategy"], slack=slack(route / "summary.txt"))
    export_netlist(vivado, checkpoint, netlist_dir, plan["wrapper"], netlist_mode)
    if args.mode in ("timing", "routed"):
        # The route step fingerprints the constrained checkpoint before using
        # it. A cache miss recreates it; a cache hit uses the selected route.
        constrained.unlink(missing_ok=True)
    result["checkpoint"] = str(checkpoint)
    return write_implementation(stamp, result, netlist_dir, netlist_mode)


def export_netlist(vivado, checkpoint, netlist_dir, top, mode):
    netlist_dir.mkdir(exist_ok=True)
    run_logged([vivado, "-mode", "batch", "-notrace", "-nojournal", "-log", "netlist.log",
         "-source", ROOT / "scripts/vivado/gate_level.tcl", "-tclargs", "netlist",
         checkpoint, netlist_dir, top, mode], cwd=netlist_dir, log=netlist_dir / "run.log", check=True)
    names = ["netlist.v", "netlist.sdf"] if mode == "timing" else ["netlist.v"]
    for name in names:
        implementation.compress_file(netlist_dir / name)
    if mode != "timing":
        (netlist_dir / "netlist.sdf.gz").unlink(missing_ok=True)


def materialize_netlist(source, directory, mode):
    netlist = directory / "netlist.v"
    opener = gzip.open if source.suffix == ".gz" else open
    with opener(source, "rb") as raw, netlist.open("wb") as output:
        if mode == "timing":
            # Vivado embeds the export directory's absolute SDF path. Point
            # the simulation copy at the SDF beside the compiled model.
            for line in raw:
                output.write(re.sub(rb'(\$sdf_annotate\s*\(\s*")[^"]+(")', rb'\g<1>netlist.sdf\g<2>', line))
        else:
            shutil.copyfileobj(raw, output)
    if mode == "timing":
        sdf = netlist_artifact(source.parent, "netlist.sdf")
        opener = gzip.open if sdf.suffix == ".gz" else open
        with opener(sdf, "rb") as raw, (directory / "netlist.sdf").open("wb") as output:
            shutil.copyfileobj(raw, output)
    return netlist


def compile_view(layout, plan, mode, directory, view, *, toolchain="vivado"):
    """Compile an Xsim or Questa snapshot of the bench and its selected DUT view."""
    bench_sources = [*SUPPORT, *plan["support"], plan["bench"]]
    if toolchain == "quartus":
        vlib = simulators.tool("VLIB", "vlib", bin_env="QUESTA_BIN")
        vlog = simulators.tool("VLOG", "vlog", bin_env="QUESTA_BIN")
        run_logged([vlib, "work"], cwd=directory, log=directory / "library.log", check=True)
        includes = [f"+incdir+{path}" for path in dict.fromkeys([*layout.include_dirs, BENCHES, plan["bench"].parent])]
        defines = ["+define+PRISM_GATE_LEVEL_SOC"] if plan.get("soc_program_case") else []
        if view == "netlist":
            netlist = materialize_netlist(Path(plan["netlist"]), directory, "functional")
            run_logged([vlog, "-work", "work", "-timescale", "1ns/1ps", netlist],
                       cwd=directory, log=directory / "compile_netlist.log", check=True)
            defines = ["+define+SYNTHESIS", *defines]
            sources = bench_sources
        else:
            sources = [*plan["rtl"], *bench_sources]
            defines = ["+define+PRISM_GATE_LEVEL_RTL", *(["+define+SYNTHESIS"] if view == "rtl" else []), *defines]
        run_logged([vlog, "-sv", "-mfcu", "-work", "work", "-timescale", "1ns/1ps", *defines, *includes,
                    *[source for source in sources if source.suffix in (".sv", ".v")]],
                   cwd=directory, log=directory / "compile.log", check=True)
        return
    defines = []
    elaborate = [tool("XELAB", "xelab"), "-debug", "off", "--timescale", "1ns/1ps", "--relax"]
    if view == "netlist":
        netlist = materialize_netlist(Path(plan["netlist"]), directory, mode)
        sources = [netlist, glbl_source(), *bench_sources]
        library = "simprims_ver" if mode == "timing" else "unisims_ver"
        elaborate += ["-L", library, "-L", "secureip"]
        if mode == "timing":
            elaborate += TIMING_ELABORATION
        elaborate += [f"work.{plan['top']}", "work.glbl"]
        defines = ["-d", "SYNTHESIS"]
        if mode == "timing":
            defines += ["-d", "XIL_TIMING"]
    else:
        sources = [*plan["rtl"], *bench_sources]
        defines = ["-d", "PRISM_GATE_LEVEL_RTL"] + (["-d", "SYNTHESIS"] if view == "rtl" else [])
        elaborate += [f"work.{plan['top']}"]
    if plan.get("soc_program_case"):
        defines += ["-d", "PRISM_GATE_LEVEL_SOC"]
        elaborate += ["-generic_top", "PROGRAM=1"]
    elaborate += ["-s", "snapshot"]
    run_logged([tool("XVLOG", "xvlog"), "-sv", "--relax", *defines, *layout.xsim_flags(), "-i", BENCHES,
         "-i", plan["bench"].parent, *[source for source in sources if source.suffix in (".sv", ".v")]],
        cwd=directory, log=directory / "compile.log", check=True)
    _, log = run_logged(elaborate, cwd=directory, log=directory / "elaborate.log", check=True)
    # Xelab annotates the netlist's $sdf_annotate call; a timing run without its
    # success report would compare a netlist without routed delays.
    if view == "netlist" and mode == "timing" and "SDF backannotation was successful" not in log:
        raise RuntimeError(f"SDF annotation did not succeed; see {directory / 'elaborate.log'}")


def simulate(layout, plan, args, directory, *, view, image, cycles=None):
    """Run a view with case-specific inputs and outputs."""
    if directory.exists():
        shutil.rmtree(directory)
    directory.mkdir(parents=True)
    toolchain = getattr(args, "toolchain", "vivado")
    models = getattr(args, 'models', {})
    key = (plan["top"], plan.get("netlist"), args.mode, view, toolchain)
    if key not in models:
        compile_view(layout, plan, args.mode, directory, view, toolchain=toolchain)
        models[key] = directory
    getattr(args, 'case_models', set()).add(models[key])
    plusargs = [f"CLOCK_PERIOD_PS={round(1e6 / args.cpu_mhz)}", f"PERIPHERAL_PERIOD_PS={round(1e12 / layout.peripheral_hz)}",
                f"TRACE={directory / 'trace.txt'}", f"DUMP={directory / 'dump.hex'}",
                f"IMAGE={image}", f"LATENCY={args.latency}", f"MAX_CYCLES={args.max_cycles}"]
    if view == "reference":
        plusargs += ["RUN_TO_HALT", "FINISH_ON_WFI"]
    else:
        plusargs += [f"CYCLES={cycles}"]
    if toolchain == "quartus":
        vsim = simulators.tool("VSIM", "vsim", bin_env="QUESTA_BIN")
        command = [vsim, "-c", "-t", "1ps", "-onfinish", "exit", "-do", "onbreak {quit -f}; run -all; quit -f"]
        if view == "netlist":
            for library in quartus.sim_libraries(getattr(args, "family", None)):
                command += ["-L", library]
        if plan.get("soc_program_case"):
            command.append(f"-g/{plan['top']}/PROGRAM=1")
        command += [f"+{plusarg}" for plusarg in plusargs]
        command.append(f"work.{plan['top']}")
    else:
        command = [tool("XSIM", "xsim"), "snapshot", "-R"]
        for plusarg in plusargs:
            command += ["-testplusarg", plusarg]
    returncode, log = run_logged(command, cwd=models[key], log=directory / "simulate.log")
    parsed = simulators.normalize_log("questa" if toolchain == "quartus" else "xsim", log)
    failures = [line for line in parsed.splitlines()
                if re.match(r"^(Fatal|FATAL|Error|ERROR)\b", line) or simulators.error_seen(line)]
    windows = re.findall(r"GATE_LEVEL_WINDOW cycles=(\d+)", log)
    if returncode or failures or len(windows) != 1:
        reason = failures[0] if failures else (f"exit {returncode}" if returncode else "no window end")
        raise RuntimeError(f"{view} simulation failed: " + reason +
                           f"; see {directory / 'simulate.log'}")
    window_cycles = int(windows[0])
    if window_cycles < 1 or (cycles is not None and window_cycles != cycles):
        raise RuntimeError(f"{view} simulation ended at cycle {window_cycles}, expected {cycles}")
    result = {"log": str(directory / "simulate.log"), "window_cycles": window_cycles,
              "retired": "GATE_LEVEL_RETIRED" in log}
    halt = re.search(r"GATE_LEVEL_HALT cycle=(\d+)", log)
    if halt:
        result["halt_cycle"] = int(halt.group(1))
    if view == "netlist" and args.mode == "timing":
        violations = [line for line in log.splitlines() if TIMING_CHECK.search(line)]
        result["timing_violations"] = len(violations)
        result["first_violations"] = violations[:MAX_REPORTED]
    return result


def glbl_source():
    xvlog = shutil.which(tool("XVLOG", "xvlog"))
    if xvlog is None:
        raise RuntimeError("xvlog is not on PATH")
    path = Path(xvlog).resolve().parents[1] / "data/verilog/src/glbl.v"
    if not path.is_file():
        raise RuntimeError(f"Missing Vivado glbl.v at {path}")
    return path


def read_trace(path):
    changes = []
    for line in Path(path).read_text().splitlines():
        cycle, value = line.split()
        cycle = int(cycle)
        value = value.lower()
        if cycle < 1 or (changes and cycle <= changes[-1][0]):
            raise ValueError(f'{path}: trace cycles must increase from cycle 1')
        if not re.fullmatch(r'[0-9a-fxz]+', value) or (changes and len(value) != len(changes[0][1])):
            raise ValueError(f'{path}: invalid or inconsistent trace width')
        changes.append((cycle, value))
    if not changes or changes[0][0] != 1:
        raise ValueError(f'{path}: trace must contain its initial sample at cycle 1')
    return changes


def nibble_mismatch(reference, actual):
    """Positions where a known reference nibble differs from the actual one."""
    if len(reference) != len(actual):
        return [0]
    return [i for i, (r, a) in enumerate(zip(reference, actual))
            if r not in "xz" and r != a]


def compare_traces(reference_path, actual_path, cycles, peripheral_nibbles=0):
    """First differences between two change-only traces over cycles 1..cycles.

    The low peripheral_nibbles hex digits hold outputs of another clock domain:
    they must take the same sequence of values, and the cycle offset between
    the runs may change by at most PERIPHERAL_SKEW cycles from one change to
    the next. The rest is compared every cycle.
    """
    if cycles < 1:
        return ['Trace comparison window must be positive']
    try:
        reference = read_trace(reference_path)
        actual = read_trace(actual_path)
    except ValueError as error:
        return [str(error)]
    if peripheral_nibbles < 0 or peripheral_nibbles > min(len(reference[0][1]), len(actual[0][1])):
        return ['Peripheral trace width exceeds the observed word']
    errors = []
    if peripheral_nibbles:
        errors = compare_crossing(reference, actual, cycles, peripheral_nibbles)
        reference = [(cycle, value[:-peripheral_nibbles]) for cycle, value in reference]
        actual = [(cycle, value[:-peripheral_nibbles]) for cycle, value in actual]
    points = sorted({cycle for cycle, _ in reference} | {cycle for cycle, _ in actual})
    expected_value = actual_value = None
    r = a = 0
    for cycle in points:
        if cycle > cycles:
            break
        while r < len(reference) and reference[r][0] <= cycle:
            expected_value = reference[r][1]
            r += 1
        while a < len(actual) and actual[a][0] <= cycle:
            actual_value = actual[a][1]
            a += 1
        if expected_value is None or actual_value is None:
            errors.append(f"cycle {cycle}: trace missing")
        elif nibble_mismatch(expected_value, actual_value):
            errors.append(f"cycle {cycle}: RTL {expected_value} netlist {actual_value}")
        if len(errors) >= MAX_REPORTED:
            break
    return errors


def compare_crossing(reference, actual, cycles, nibbles):
    """Compare the low nibbles as value sequences whose spacing is preserved."""
    def changes(trace):
        result = []
        for cycle, value in trace:
            if cycle <= cycles and (not result or result[-1][1] != value[-nibbles:]):
                result.append((cycle, value[-nibbles:]))
        return result
    expected = changes(reference)
    observed = changes(actual)
    errors = []
    if nibble_mismatch(expected[0][1], observed[0][1]):
        errors.append(f'peripheral initial outputs: RTL {expected[0][1]} netlist {observed[0][1]}')
    offset = None
    for (expected_cycle, expected_value), (observed_cycle, observed_value) in zip(expected[1:], observed[1:]):
        shift = observed_cycle - expected_cycle
        if nibble_mismatch(expected_value, observed_value) or (offset is not None and abs(shift - offset) > PERIPHERAL_SKEW):
            errors.append(f"peripheral outputs: RTL {expected_value} at cycle {expected_cycle}, "
                          f"netlist {observed_value} at cycle {observed_cycle}")
            break
        offset = shift
    if not errors and len(expected) != len(observed):
        errors.append(f"peripheral outputs: RTL changes {len(expected)} times, netlist {len(observed)} times")
    return errors


def compare_images(reference_path, actual_path, expected_words=None):
    reference = [line.strip().lower() for line in Path(reference_path).read_text().splitlines()
                 if line.strip() and not line.lstrip().startswith("//")]
    actual = [line.strip().lower() for line in Path(actual_path).read_text().splitlines()
              if line.strip() and not line.lstrip().startswith("//")]
    if not reference or not actual:
        return ['Memory image is empty']
    if expected_words is not None and (len(reference) != expected_words or len(actual) != expected_words):
        return [f'Memory images must contain {expected_words} words; got {len(reference)} and {len(actual)}']
    if any(not re.fullmatch(r'[0-9a-fxz]{8}', word) for word in [*reference, *actual]):
        return ['Memory image contains an invalid 32-bit word']
    if len(reference) != len(actual):
        return [f"memory image lengths differ: {len(reference)} and {len(actual)} words"]
    errors = [f"word 0x{i:04x}: RTL {e} netlist {g}" for i, (e, g) in enumerate(zip(reference, actual))
              if nibble_mismatch(e, g)]
    return errors[:MAX_REPORTED]


def run_scope(layout, scope, args, output, *, bench=None, case=None):
    work = output / (scope if bench is None else bench.top)
    if case is not None:
        work /= case["name"]
    work.mkdir(parents=True, exist_ok=True)
    report = {"scope": scope, "soc": layout.name, "mode": args.mode, "cpu_mhz": args.cpu_mhz,
              "part": args.part, "status": "failed"}
    if getattr(layout, 'multitile', False):
        report["tiles"] = layout.tile_records
    if case is not None:
        report.update(bench=bench.top, case=case["name"])
    args.case_models = set()
    try:
        plan = scope_plan(layout, scope)
        report["boundary"] = plan["profile"]
        if case is None:
            program = (args.program or DEFAULT_PROGRAMS[scope]).resolve()
            program_kind(scope, program)
            report["program"] = str(program)
            env = {**os.environ, "CONFIG": str(layout.config_path)}
            run_logged([sys.executable, ROOT / "verification/program_io.py", "prepare", program, work / "program"],
                cwd=ROOT, log=work / "program.log", env=env, check=True)
            image = work / "image.hex"
            shutil.copyfile(work / "program" / "image.hex", image)
        else:
            program = case["programs"][0]
            report["program"] = str(program["source"]) if "source" in program else f"stress seed {program['stress_seed']}"
            _, _, image = bench_cases.prepare(bench, case, layout, work)
            if scope == "soc":
                plan.update(bench=bench.source, top=bench.top, support=[*plan["support"], plan["bench"]],
                            soc_program_case=True)
        key = (scope, args.mode)
        if key not in args.implementations:
            args.implementations[key] = implement(layout, scope, plan, args, output / scope / "implementation")
        implementation = args.implementations[key]
        plan["netlist"] = implementation["netlist"]
        report["implementation"] = implementation
        if args.mode == "timing" and min(implementation["slack"].values()) < 0:
            raise RuntimeError(f"Routed timing fails at {args.cpu_mhz} MHz (setup {implementation['slack']['setup']} ns, "
                               f"hold {implementation['slack']['hold']} ns); see "
                               f"{implementation['route']}/timing_summary.rpt")
        runs = work / "runs"
        cycles = args.cycles
        if cycles is None:
            reference = simulate(layout, plan, args, runs / "reference", view="reference", image=image)
            if "halt_cycle" not in reference:
                raise RuntimeError("Reference run ended without a halt; supply --cycles")
            cycles = reference["halt_cycle"]
            report["reference"] = reference
        report["window_cycles"] = cycles
        report["rtl"] = simulate(layout, plan, args, runs / "rtl", view="rtl", image=image, cycles=cycles)
        report["netlist"] = simulate(layout, plan, args, runs / "netlist", view="netlist", image=image, cycles=cycles)
        mismatches = compare_traces(runs / "rtl/trace.txt", runs / "netlist/trace.txt", cycles,
                                    plan.get("peripheral_nibbles", 0))
        words = layout.memory['ram_bytes'] // 4
        mismatches += compare_images(runs / "rtl/dump.hex", runs / "netlist/dump.hex", words)
        report["mismatches"] = mismatches
        failures = []
        if mismatches:
            failures.append(f"{len(mismatches)} trace/memory mismatch(es), first: {mismatches[0]}")
        if report["netlist"].get("timing_violations"):
            failures.append(f"{report['netlist']['timing_violations']} timing-check violation(s), first: "
                            f"{report['netlist']['first_violations'][0]}")
        if failures:
            raise RuntimeError("; ".join(failures))
        report["status"] = "passed"
    except (OSError, EOFError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        report["error"] = str(error)
        args.failed_models.update(args.case_models)
    write_report(work, report)
    return report


def write_report(work, report):
    (work / "gate_level.json").write_text(json.dumps(report, indent=2, default=str) + "\n")
    lines = [f"# Gate-level simulation: {report['soc']} {report['scope']} scope", "",
             f"- Result: **{report['status']}**",
             f"- Mode: {report['mode']}, {report['cpu_mhz']} MHz, {report['part']}"]
    if "case" in report:
        lines.append(f"- Case: `{report['bench']} {report['case']}`")
    if "program" in report:
        lines.append(f"- Program: `{report['program']}`; bench boundary: {report['boundary']}")
    if report.get("implementation", {}).get("synthesis_audit"):
        lines.append(f"- Synthesis structural audit, separate from the comparison: "
                     f"{report['implementation']['synthesis_audit']}")
    slack_values = report.get("implementation", {}).get("slack")
    if slack_values:
        note = "" if report["mode"] == "timing" else " (informational; this mode simulates without delays)"
        lines.append(f"- Routed slack: setup {slack_values['setup']} ns, hold {slack_values['hold']} ns{note}")
    if "window_cycles" in report:
        lines.append(f"- Compared cycles: {report['window_cycles']}")
    if isinstance(report.get("rtl"), dict):
        lines.append("- Retirement records: " + ("compared" if report["rtl"].get("retired") else
                     "none compared; a wrong register value shows only when it reaches a compared signal or RAM"))
    if report["mode"] == "timing" and isinstance(report.get("netlist"), dict):
        lines.append(f"- Timing-check violations: {report['netlist'].get('timing_violations', 'n/a')}")
    if report.get("error"):
        lines += ["", "```text", report["error"], "```"]
    (work / "REPORT.md").write_text("\n".join(lines) + "\n")
    print("\n".join(lines), flush=True)


def report_label(report):
    if "case" in report:
        return f"{report['bench']} CASE={report['case']}"
    return report.get("bench", report.get("scope"))


def available_scopes(layout):
    if getattr(layout, 'multitile', False):
        return ["soc"]
    scopes = ["soc", "tile"]
    if "core_gate_level" in layout.core.get("entrypoints", {}):
        scopes.append("core")
    return scopes


def run(layout, scope, output, *, mode='timing', cpu_mhz, part, threads=4, latency=2, cycles=None,
        max_cycles=None, program=None, bench=None, case_name=None, goal=implementation.DEFAULT_GOAL,
        effort=implementation.DEFAULT_EFFORT, toolchain='vivado', family=None,
        architecture=memory_primitives.Undeclared('This gate-level run')):
    """Run the simulation case inventory, a selection, or one boundary workload.

    cpu_mhz is the analysis clock; latency is the tile/core bench memory latency;
    goal and effort are the GOAL and EFFORT values. architecture supplies the
    netlist's memory primitives; the RTL side compiles the portable files.
    """
    if cpu_mhz <= 0 or not 1 <= threads <= 8 or latency < 1 or (max_cycles is not None and max_cycles < 1):
        raise ValueError("cpu-mhz must be positive, threads 1..8, latency and max-cycles at least 1")
    if cycles is not None and cycles < 1:
        raise ValueError("cycles must be positive")
    program = Path(program) if program is not None else None
    bench = Path(bench) if bench is not None else None
    options = argparse.Namespace(program=program, mode=mode, cpu_mhz=cpu_mhz, part=part, threads=threads,
                                 latency=latency, cycles=cycles, toolchain=toolchain, family=family,
                                 architecture=architecture,
                                 max_cycles=dcache.cycle_limit(2_000_000, layout, explicit=max_cycles),
                                 goal=goal, effort=effort, models={}, implementations={}, failed_models=set())
    output = Path(output).resolve()
    output.mkdir(parents=True, exist_ok=True)
    reports = []
    try:
        if scope is not None:
            if getattr(layout, 'multitile', False) and scope != 'soc':
                reports.append({"scope": scope, "status": "skipped",
                                "reason": f"the {scope} netlist view requires a scalar SoC; use BOUNDARY=soc or a scalar SoC"})
            elif scope == 'soc' and getattr(layout, 'external_memory', False):
                reports.append({"scope": scope, "status": "skipped",
                                "reason": "the SoC netlist fixture requires a physical RAM debug port"})
            elif scope == "core" and "core_gate_level" not in getattr(layout, 'core', {}).get("entrypoints", {}):
                reports.append({"scope": scope, "status": "skipped", "reason": "the selected core supplies no netlist bench"})
            else:
                if mode == "timing":
                    require_timing_netlist(layout, scope, f"BOUNDARY={scope}")
                reports.append(run_scope(layout, scope, options, output))
        else:
            records = [(name, description, case, skip_reason(layout, name, description, case))
                       for name, description, case in selected_cases(layout, bench, case_name, program)]
            if mode == "timing":
                benches = dict.fromkeys((name, description.runner['gls_scope'])
                                        for name, description, _, reason in records if reason is None)
                for name, boundary in benches:
                    require_timing_netlist(layout, boundary, name)
            for name, description, case, reason in records:
                if reason:
                    report = {"bench": name, "status": "skipped", "reason": reason}
                    if case is not None:
                        report["case"] = case["name"]
                else:
                    boundary = description.runner['gls_scope']
                    selected = argparse.Namespace(**vars(options))
                    selected.latency = case.get("memory_latency", description.memory_latency or latency)
                    selected.max_cycles = dcache.cycle_limit(case.get("max_cycles", 5_000_000), layout,
                                                             explicit=max_cycles)
                    report = run_scope(layout, boundary, selected, output, bench=description, case=case)
                if report["status"] == "skipped":
                    print(f"SKIP {report_label(report)}: {reason}", flush=True)
                else:
                    print(f"{'PASS' if report['status'] == 'passed' else 'FAIL'} {report_label(report)}", flush=True)
                reports.append(report)
    finally:
        # Snapshots serve multiple cases, so defer cleanup until every case
        # finishes. Keep any model a failed comparison used for debugging.
        simulator = "questa" if options.toolchain == "quartus" else "xsim"
        for directory in set(options.models.values()) - options.failed_models:
            simulators.cleanup(simulator, directory)
            (directory / "netlist.v").unlink(missing_ok=True)
            for pattern in ("*.pb", "*.sdf"):
                for path in directory.glob(pattern):
                    path.unlink()
    if scope is not None:
        for report in reports:
            if report["status"] == "skipped":
                print(f"SKIP {report_label(report)}: {report['reason']}", flush=True)
        summary = ", ".join(f"{report_label(report)} {report['status']}" for report in reports)
    else:
        summary = ", ".join(f"{sum(report['status'] == status for report in reports)} {status}"
                            for status in ("passed", "failed", "skipped"))
    print("Gate-level summary: " + summary, flush=True)
    return reports
