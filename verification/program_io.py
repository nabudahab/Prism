#!/usr/bin/env python3
"""Prepare program images, launch Spike and compare retirement/RAM artifacts.

Run: python3 verification/program_io.py prepare PROGRAM OUTPUT
CONFIG selects the SoC for the CLI. In-process callers pass layout=.
C programs use benchmarks/start.S. C and assembly fixtures enter at the
selected RAM base. Preparation writes program.elf, program.bin and image.hex
with installed-RAM padding.
Rejects a wrong entry address, an image larger than RAM and any mismatch."""
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from scripts.build.artifacts import execute, store, tool_identity, reset_case
from scripts.build.layout import Layout
from scripts.build_image import format_words
from scripts.compile_commands import entries, publish, write_database
from scripts.build import isa

# prism_rv32_rom_restart_v2 enters the boot service's restart path at ROM + 0x40.
RESTART_CONTRACT = 'prism_rv32_rom_restart_v2'
RESTART_OFFSET = 0x40

def benchmark_programs(requested=None):
    """Select benchmark_main workloads whose images execute directly from RAM."""
    from scripts.build import manifests
    selected = []
    for source in requested or sorted((ROOT / 'benchmarks').glob('*.c')):
        source = Path(source).resolve()
        metadata = source.with_suffix('.toml')
        kind = manifests.load(metadata, manifests.fields('kind')).get('kind', 'ram') if metadata.is_file() else 'ram'
        if kind not in ('ram', 'application'):
            raise ValueError(f'{metadata}: kind must be ram or application')
        if kind == 'application':
            reason = f'{source}: boot-service application; run its applicable system_tb case with make sim <SoC> BENCH=system_tb CASE=<case>'
            if requested:
                raise ValueError(reason)
            print('SKIP benchmark ' + reason, flush=True)
            continue
        selected.append(source)
    # Each stem names its own output directory. Reject collisions before building.
    if not selected or len({source.stem for source in selected}) != len(selected):
        raise ValueError('Need RAM workloads with unique names')
    return selected


def build_fingerprint(sources):
    """Identify model inputs by content, including edits made during a build."""
    digest = hashlib.sha256()
    digest.update(tool_identity())
    prefix = str(ROOT) + os.sep
    for path in sorted(set(Path(p).resolve() for p in sources)):
        digest.update(str(path).removeprefix(prefix).encode())
        digest.update(path.read_bytes())
    return digest.hexdigest()


def write_reference_mask(work, *, layout=None):
    """Map the ELF's half-open unchecked byte range onto the final RAM dump."""
    layout = layout if layout is not None else Layout()
    ram_bytes = layout.memory["ram_bytes"]
    elf = work / "program.elf"
    nm = os.environ.get("CROSS_COMPILE", "riscv-none-elf-") + "nm"
    output = subprocess.check_output([nm, "--defined-only", elf], text=True)
    symbols = {fields[2]: int(fields[0], 16) for line in output.splitlines()
               if len(fields := line.split()) == 3}
    try:
        start = symbols["__unchecked_start"]
        end = symbols["__unchecked_end"]
    except KeyError as error:
        raise ValueError(f"{elf}: missing ELF symbol {error.args[0]}") from error
    # The dump and mask each have one line per 32-bit RAM word.
    if start % 4 or end % 4:
        raise ValueError(f"{elf}: .unchecked [{start:#x}, {end:#x}) must be word aligned")
    base = layout.memory["ram_base"]
    limit = base + ram_bytes
    if not base <= start <= end <= limit:
        raise ValueError(f"{elf}: .unchecked requires {base:#x} <= start ({start:#x}) "
                         f"<= end ({end:#x}) <= {limit:#x} within installed RAM")
    (work / "spike.mask").write_text("1\n" * ((start - base) // 4) +
                                    "0\n" * ((end - start) // 4) +
                                    "1\n" * ((limit - end) // 4))


def compare_memory(actual_path, expected_path, mask_path, *, layout=None, model=None):
    """Return up to eight word mismatches from full-size RAM dumps.

    model, a multi-hart MemoryModel, accepts racing final bytes that differ
    from Spike's retirement order."""
    layout = layout if layout is not None else Layout()
    ram_bytes = layout.memory["ram_bytes"]
    base = layout.memory["ram_base"]
    actual = actual_path.read_text().splitlines()
    expected = expected_path.read_text().splitlines()
    if len(actual) != ram_bytes // 4 or len(expected) != ram_bytes // 4:
        return ["Memory dump has the wrong length"]
    mask = mask_path.read_text().splitlines()
    if len(mask) != len(expected) or not set(mask) <= {"0", "1"}:
        return [f"{mask_path}: expected one 0 or 1 per RAM word"]
    if model is not None:
        return model.final_errors([int(word, 16) for word in actual], [int(word, 16) for word in expected],
                                  [flag == "1" for flag in mask])
    errors = []
    for i, (a, e, compare) in enumerate(zip(actual, expected, mask)):
        if compare == "1" and int(a, 16) != int(e, 16):
            errors.append(f"memory 0x{base + i * 4:08x}: RTL=0x{a}, Spike=0x{e}")
            if len(errors) == 8:
                break
    return errors


def prepare_program(program, work, *, fixture_isa=None, application=False,
                    defines=(), layout=None):
    """Build for the selected RAM region and pad the word image to its installed size."""
    layout = layout if layout is not None else Layout()
    ram_bytes = layout.memory["ram_bytes"]
    compiler = layout.software_target['compiler']
    march = fixture_isa or compiler['march']
    abi = isa.validate_abi(isa.parse(fixture_isa)) if fixture_isa else compiler['abi']
    work.mkdir(parents=True, exist_ok=True)
    reset_case(work)
    program = program.resolve()
    source = program.read_text()
    gcc = (os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc')
    objcopy = (os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'objcopy')
    defines = [f"-D{value}" for value in defines]
    if application:
        from scripts.firmware import build
        build('app', work, program, selected_layout=layout)
    elif program.suffix == ".c":
        startup = ROOT / "benchmarks/start.S"
        linker = ROOT / "benchmarks/link.ld"
        command = [gcc, "-march=" + march, "-mabi=" + abi, "-O2", "-ffreestanding",
                 "-fno-builtin", "-fno-pic", "-fno-stack-protector", "-msmall-data-limit=0",
                 "-fno-unwind-tables", "-fno-asynchronous-unwind-tables", "-mno-relax",
                 "-nostdlib", "-nostartfiles", "-I", program.parent, "-I", layout.generated,
                 "-I", ROOT / "firmware/include", *defines]
        records = entries([str(program)], list(map(str, command)))
        write_database(work / 'compile_commands.json', records)
        publish(records)
        execute([*command, "-Wl,--no-relax", "-L", layout.generated, "-T", linker, startup, program,
                 "-o", work / "program.elf"], work / "assemble.log")
    else:
        prefix = '#include "prism_memory_map.h"\n.option norvc\n.option norelax\n.section .text\n.global _start\n'
        if not re.search(r"^\s*_start\s*:", source, re.M):
            prefix += "_start:\n"
        assembly = work / "program.S"
        # The copy lives in work/, so -I program.parent keeps includes beside the source working.
        assembly.write_text(prefix + source + "\n")
        linker = ROOT / 'boot/linker.ld'
        execute([gcc, "-march=" + march, "-mabi=" + abi, "-nostdlib", "-nostartfiles",
                 "-mno-relax", "-x", "assembler-with-cpp", "-I", program.parent, "-I", layout.generated,
                 *defines, "-Wl,--defsym=RAW_IMAGE=1", "-Wl,--no-relax", "-L", layout.generated,
                 "-T", linker, assembly, "-o", work / "program.elf"], work / "assemble.log")
    elf = (work / "program.elf").read_bytes()
    # ELF32 e_entry occupies four bytes at offset 24. Raw runs start at RAM
    # base, while the boot service enters applications through their header.
    expected_base = layout.memory["ram_base"]
    if not application and int.from_bytes(elf[24:28], "little") != expected_base:
        raise RuntimeError("_start must match the selected execution base")
    execute([objcopy, "-O", "binary", "--gap-fill=0", work / "program.elf",
             work / "program.bin"], work / "objcopy.log")
    image = (work / "program.bin").read_bytes()
    if len(image) > ram_bytes:
        raise RuntimeError(f"Program exceeds {ram_bytes} bytes of RAM")
    # Zero-fill BSS and the rest of installed RAM for identical initial memory.
    (work / "image.hex").write_text(format_words(image, ram_bytes, 0))


def reference_fingerprint(spike_root, spike_lib):
    """Include Spike's headers, link libraries and compiler selection in adapter reuse."""
    headers = list(spike_root.glob('*.h'))
    for directory in ('riscv', 'fesvr', 'softfloat', 'build'):
        headers.extend((spike_root / directory).rglob('*.h'))
    libraries = sorted({path.resolve() for name in ('riscv', 'fesvr', 'softfloat', 'disasm')
                        for path in spike_lib.glob(f'lib{name}.*') if path.is_file()})
    identity = {'sources': build_fingerprint([ROOT / 'verification/spike_reference.cpp',
                                             Path(__file__), *headers]),
                'include_root': str(spike_root), 'library_root': str(spike_lib),
                'libraries': [(str(path), path.stat().st_size, path.stat().st_mtime_ns)
                              for path in libraries]}
    return hashlib.sha256(json.dumps(identity, sort_keys=True).encode()).hexdigest()


def spike_isa(capabilities):
    """Return Spike's ISA for a core: its compiler ISA, plus Za<N>rs when its LR/SC
    reservation set is larger than a word.

    Without Za<N>rs, Spike reserves the LR's exact address, which behaves as a
    4-byte set for the aligned LR.W and SC.W that RV32 allows."""
    isa = capabilities['compiler_march']
    size = capabilities.get('reservation_bytes', 4)
    base, *named = isa.split('_')
    if size == 4 or ('a' not in base[4:] and 'zalrsc' not in named):
        return isa
    if size not in (8, 16, 32, 64, 128, 256, 512):
        raise ValueError(f'Spike models LR/SC reservation sets of 4 to 512 bytes; this core reserves {size}')
    return f'{isa}_za{size}rs'


def spike_isas(layout, harts):
    """Return one Spike ISA string per hart, or a single ISA when identical."""
    if getattr(layout, 'multitile', False):
        tiles = layout.tiles[:harts]
        if len(tiles) != harts:
            raise ValueError(f'Expected at least {harts} tile(s), got {len(tiles)}')
        isas = [spike_isa(tile.core['capabilities']) for tile in tiles]
        return ','.join(isas) if len(set(isas)) > 1 else isas[0]
    return spike_isa(layout.core['capabilities'])


def restart_rom(work, boot, *, layout):
    """Write rom.bin: the boot service's ROM as harts fetch it after a restart request.

    boot is the boot service build directory. system.sv's restart overlay
    returns a jump to the restart entry for each hart's first fetch at the ROM
    base; this image holds that jump in its first two words. Unused words hold
    0x13 (nop), as in the RTL ROM image."""
    if layout.assembly.get('interfaces', {}).get('application_restart') != RESTART_CONTRACT:
        raise ValueError(f'Booting Spike from ROM requires {RESTART_CONTRACT}')
    base = layout.memory['rom_base']
    size = layout.memory['rom_bytes']
    image = (Path(boot) / 'program.bin').read_bytes()
    if not 8 <= len(image) <= size or size % 4:
        raise ValueError(f'{boot}: boot service image must fit within the {size}-byte ROM')
    image += b'\0' * (-len(image) % 4)
    image += (0x13).to_bytes(4, 'little') * ((size - len(image)) // 4)
    restart = base + RESTART_OFFSET
    lui = ((restart + 0x800) & 0xfffff000) | 0x2b7 # lui t0, %hi(restart)
    jalr = ((restart & 0xfff) << 20) | (5 << 15) | 0x67 # jalr x0, %lo(restart)(t0)
    path = work / 'rom.bin'
    path.write_bytes(lui.to_bytes(4, 'little') + jalr.to_bytes(4, 'little') + image[8:])
    return path


def software_interrupt_registers(layout):
    """Return the msip_set and msip_clear addresses of the boot service's interrupt
    controller, the device at the irq region that drives software interrupts, or None."""
    base = layout.memory['mmio']['regions'].get('irq', {}).get('base')
    for device in layout.peripherals:
        data = device['data']
        if device['base'] != base or 'software_port' not in data.get('interrupt_controller', {}):
            continue
        offsets = {register['name']: register['offset'] for register in data.get('registers', [])}
        if {'msip_set', 'msip_clear'} <= offsets.keys():
            return device['base'] + offsets['msip_set'], device['base'] + offsets['msip_clear']
    return None


def reference_adapter(spike_root, spike_lib):
    """CI workers share the adapter checked by the job's Spike preflight."""
    fingerprint = reference_fingerprint(spike_root, spike_lib)
    if shared := os.environ.get('PRISM_CI_SPIKE'):
        tools = Path(shared) / fingerprint
        tools.mkdir(parents=True, exist_ok=True)
    else:
        tools = store().cache('spike-reference-' + fingerprint[:16])
    spike_source = ROOT / "verification/spike_reference.cpp"
    reference = tools / "spike_reference"
    identity = tools / 'inputs.sha256'
    with (tools / '.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if reference.exists() and identity.exists() and identity.read_text().strip() == fingerprint:
            return reference
        identity.unlink(missing_ok=True)
        compiler = [os.environ.get("CXX", "g++"), "-std=c++20", "-O2"]
        inputs = [spike_source, "-I", spike_root, "-I", spike_root / "build",
                  "-I", spike_root / "riscv", "-I", spike_root / "fesvr"]
        if shared and os.environ.get('CCACHE_DIR') and shutil.which('ccache'):
            # Preprocess on each runner so a header earlier on the search path takes effect.
            obj = tools / "spike_reference.o"
            execute(["ccache", *compiler, "-c", *inputs, "-o", obj], tools / "spike_compile.log",
                    env=dict(os.environ, CCACHE_NODIRECT="1"))
            inputs = [obj]
        execute([*compiler, *inputs, "-L", spike_lib,
                 f"-Wl,-rpath,{spike_lib}", "-lriscv", "-lfesvr", "-lsoftfloat",
                 "-ldisasm", "-lpthread", "-ldl", "-o", reference], tools / "spike_build.log")
        if reference_fingerprint(spike_root, spike_lib) != fingerprint:
            raise RuntimeError('Spike adapter inputs changed while compiling; rerun verification')
        identity.write_text(fingerprint + '\n')
    return reference


def reference_command(work, max_instructions=10000, isa=None, trace='{trace}', *,
                      layout=None, harts=None, rtl_input=False, boot=None):
    """Write the final-RAM mask and return the spike_reference argv.

    Arguments: image, trace path ('{trace}' is filled in by stream_compare), RAM
    dump, instruction limit, RAM bytes, ISA (or comma-separated per-hart ISAs
    on heterogeneous tile arrays), entry address (ELF e_entry, or RAM base when
    boot is set), masked-WFI completion flag and hart count. harts defaults to
    the layout's software hart count; the native single-hart benches pass 1.
    rtl_input requests one validated RTL row on stdin per reference step. In
    standalone runs the mapped MMIO window identifies accesses that need RTL
    inputs. boot names the boot service build directory: every hart then starts
    at the ROM base and enters the application through the restart path
    (restart_rom), and stores to the interrupt controller's MSIP registers gate
    software interrupt entries."""
    if layout is None:
        layout = Layout()
    harts = harts or layout.software_target["hart_count"]
    isa = isa or spike_isas(layout, harts)
    ram_bytes = layout.memory["ram_bytes"]
    if boot is None:
        entry = int.from_bytes((work / "program.elf").read_bytes()[24:28], "little")
    else:
        entry = layout.memory["ram_base"]
    harts = harts or layout.software_target["hart_count"]
    write_reference_mask(work, layout=layout)
    if not os.environ.get("SPIKE_ROOT") or not os.environ.get("SPIKE_LIB"):
        raise RuntimeError("Set SPIKE_ROOT and SPIKE_LIB to the built Spike tree and its libraries "
                           "(docs/verification.md)")
    spike_root = Path(os.environ["SPIKE_ROOT"]).resolve()
    spike_lib = Path(os.environ["SPIKE_LIB"]).resolve()
    reference = reference_adapter(spike_root, spike_lib)
    # The positional 1 enables terminal WFI with interrupts masked.
    command = [reference, work / "program.bin", trace, work / "spike.hex", max_instructions,
               ram_bytes, isa, entry, 1, harts]
    if rtl_input:
        command.append('--rtl-stdin')
    elif mmio := layout.memory.get('mmio'):
        command.append(f'--mmio-window={mmio["base"]}:{mmio["bytes"]}')
    if boot is not None:
        rom = restart_rom(work, boot, layout=layout)
        command += [f'--rom={rom}:{layout.memory["rom_base"]}:{layout.memory["rom_bytes"]}',
                    f'--reset-pc={layout.memory["rom_base"]}']
        if registers := software_interrupt_registers(layout):
            command.append('--software-interrupt={}:{}'.format(*registers))
    return command


def run_reference(work, max_instructions=10000, isa=None, *, layout=None):
    """Run Spike while retaining its final RAM dump and discarding retirement CSV."""
    execute(reference_command(work, max_instructions, isa, trace='/dev/null', layout=layout), work / 'spike.log', timeout=30)


def record_comparison(work, errors, *, memory_checked=None):
    """Keep the durable result after fixed-size RAM dumps are discarded."""
    path = work / 'stream.json'
    result = json.loads(path.read_text())
    result['memory_checked'] = (not errors) if memory_checked is None else memory_checked
    result['passed'] = result['passed'] and not errors
    if errors:
        result['error'] = '; '.join(map(str, errors))
    path.write_text(json.dumps(result, indent=2) + '\n')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="step", required=True)
    prep = sub.add_parser("prepare")
    prep.add_argument("program", type=Path)
    prep.add_argument("output", type=Path)
    args = parser.parse_args()
    work = args.output.resolve()
    store().bind(work)
    prepare_program(args.program, work)


if __name__ == "__main__":
    try:
        from scripts.build.artifacts import session
        with session():
            sys.exit(main())
    except (OSError, RuntimeError, ValueError, subprocess.TimeoutExpired) as error:
        sys.exit(str(error))
