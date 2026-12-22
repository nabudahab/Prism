"""Run the memory primitives' benches against an FPGA architecture's own files.

Run: make sim <architecture manifest>, which lists this script in [[test_runners]], or
     PRISM_COMPONENT_MANIFEST=<architecture manifest> python3 verification/memory_architecture.py
         [--questa-source FILE] --output DIR
For each [memory_primitives] entry that names a source file, runs the
primitive's unit benches in Verilator with that file in place of the portable
one. --questa-source is a vendor model file inside the Questa installation,
compiled with the files that instantiate its modules; compiling it does not
start Questa. "portable" entries are skipped, because the primitive's own suite
runs that file.
"""
import argparse
import os
from pathlib import Path
import shutil
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from scripts.build import artifacts, memory_primitives, simulators
from scripts.build.component_tests import find_bench
from scripts.build.components import Components


def bench_runs(manifest):
    """Yield each primitive's module, bench file and sources with the architecture's file in place."""
    components = Components()
    components.load(manifest)
    architecture = memory_primitives.load(manifest)
    primitives = memory_primitives.supplied(components)
    unknown = sorted(architecture.files.keys() - set(primitives.values()))
    if unknown:
        raise ValueError(f'{manifest}: [memory_primitives] names {", ".join(unknown)}, '
                         'which no component in dependencies supplies')
    for path in components.closure(manifest):
        record = components.records[path]
        module = record.get('entrypoints', {}).get(memory_primitives.ENTRY, {}).get('top')
        if module is None or architecture.files.get(module) is None:
            continue
        sources = architecture.sources(components.sources(path, memory_primitives.ENTRY), primitives)
        for name in record.get('unit_tests', []):
            yield module, find_bench(components, path, name), sources


def questa_source(name):
    """Return the file NAME below the root of the Questa installation that holds vsim."""
    executable = shutil.which(simulators.tool('VSIM', 'vsim', bin_env='QUESTA_BIN'))
    path = Path(executable or 'vsim').absolute().parent.parent / name
    if not path.is_file():
        raise ValueError(f'{path} is missing; set QUESTA_BIN to the bin directory of a Questa installation with it')
    return path


def run(bench, sources, output):
    output.mkdir(parents=True, exist_ok=True)
    with artifacts.session([output]) as store:
        stages, model = simulators.build_stages(simulators.DEFAULT, sources=[*sources, bench], include_dirs=[bench.parent],
                                                top=bench.stem, out=output)
        for stage, command in stages:
            log = output / f'{stage}.log'
            if stage == 'compile':
                store.bind(model, generated=True)
                artifacts.compile_model(command, log, timeout=600)
            else:
                artifacts.execute(command, log, cwd=output, timeout=600)
            text = simulators.normalize_log(simulators.DEFAULT, log.read_text())
            if simulators.error_seen(text):
                raise RuntimeError(f'{bench.stem} {stage} failed; see {log}')
    if f'{bench.stem}: PASS' not in text:
        raise RuntimeError(f'{bench.stem} failed; see {log}')
    print(f'PASS {bench.stem}', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--questa-source')
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    manifest = Path(os.environ['PRISM_COMPONENT_MANIFEST']).resolve()
    vendor = [questa_source(args.questa_source)] if args.questa_source else []
    for module, bench, sources in bench_runs(manifest):
        run(bench, [*vendor, *sources], args.output.resolve() / module)


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, RuntimeError) as error:
        sys.exit(str(error))
