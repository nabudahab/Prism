#!/usr/bin/env python3
"""Assemble RV32 source into padded 32-bit-word $readmemh text.

Run: python3 scripts/build_image.py FILE --region rom|ram --output IMAGE --march ISA [--abi ABI] [--define NAME[=VALUE]]...
The SoC map comes from the selected layout, so
CONFIG selects it. The source must define _start at
the region base; boot/linker.ld links it. Rejects empty or oversize payloads and
a wrong ELF format or entry before writing the image."""
import argparse
import os
from pathlib import Path
import struct
import subprocess
import shutil
import tempfile

ROOT = Path(__file__).resolve().parents[1]
import sys
sys.path.insert(0, str(ROOT))
from scripts.build.layout import Layout
from scripts.build import isa
REGIONS = ("rom", "ram")


def word_image(binary, capacity, fill_word):
    if not binary:
        raise ValueError("The program has no loadable bytes")
    if len(binary) > capacity:
        raise ValueError(f"Image needs {len(binary)} bytes; capacity is {capacity}")
    return format_words(binary, capacity, fill_word)


def format_words(binary, capacity, fill_word):
    """Format a validated image in little-endian words for $readmemh."""
    # Pad a partial payload word with zero bytes before filling unused words.
    binary += b"\0" * (-len(binary) % 4)
    payload = "".join(f"{word:08x}\n" for (word,) in struct.iter_unpack("<I", binary))
    return payload + f"{fill_word:08x}\n" * ((capacity - len(binary)) // 4)


def build(source, output, region, defines=(), gcc=None, objcopy=None, march=None, *,
          abi=None, selected_layout=None, elf_output=None):
    if region not in REGIONS:
        raise ValueError('Image region must be rom or ram')
    layout = selected_layout if selected_layout is not None else Layout()
    compiler = layout.software_target['compiler']
    march = compiler['march'] if march is None else march
    if abi is None and march == compiler['march']:
        abi = compiler['abi']
    abi = isa.validate_abi(isa.parse(march), abi)
    base, capacity = layout.memory[region + '_base'], layout.memory[region + '_bytes']
    linker = 'linker.ld'
    fill = 0x00000013 if region == 'rom' else 0  # ROM fill: addi x0, x0, 0 (nop)
    source, output = Path(source).resolve(), Path(output).resolve()
    if source == output:
        raise ValueError("Output must not overwrite the assembly source")
    gcc = gcc or (os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc')
    objcopy = objcopy or (os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'objcopy')
    with tempfile.TemporaryDirectory(prefix="riscy-image-") as directory:
        elf, binary = Path(directory) / "image.elf", Path(directory) / "image.bin"
        # The input supplies its own global _start at the selected region origin.
        subprocess.run([gcc, "-march=" + march, "-mabi=" + abi, "-nostdlib", "-nostartfiles",
                        "-mno-relax", "-x", "assembler-with-cpp", "-I", str(source.parent), "-I", str(layout.generated),
                        *[f"-D{x}" for x in defines],
                        "-Wl,--defsym=RAW_IMAGE=1",
                        *(["-Wl,--defsym=BOOT_IMAGE=1"] if region == "rom" else []),
                        "-Wl,--defsym=_stack_top=__stack_top", "-Wl,--defsym=__stack_end=__stack_top",
                        "-Wl,--no-relax", "-L", str(layout.generated), "-T", str(ROOT / "boot" / linker),
                        str(source), "-o", str(elf)], check=True)
        elf_bytes = elf.read_bytes()
        if elf_bytes[:5] != b"\x7fELF\x01" or elf_bytes[5] != 1:
            raise ValueError("Expected a little-endian ELF32 executable")
        if int.from_bytes(elf_bytes[24:28], "little") != base:
            raise ValueError(f"Entry point must be 0x{base:08x}")
        subprocess.run([objcopy, "-O", "binary", "--gap-fill=0", str(elf), str(binary)], check=True)
        payload = binary.read_bytes()
        image = word_image(payload, capacity, fill)
        if elf_output is not None:
            elf_output = Path(elf_output)
            elf_output.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(elf, elf_output)
    # Publish only after assembly, linking, entry/capacity validation all succeed.
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(image)
    print(f"{region}: {len(payload)} / {capacity} bytes at 0x{base:08x} -> {output}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("--region", choices=REGIONS, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--define", action="append", default=[])
    parser.add_argument("--march", required=True, help="ISA accepted by the assembler")
    parser.add_argument("--abi")
    args = parser.parse_args()
    try:
        build(args.source, args.output, args.region, args.define, march=args.march, abi=args.abi)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Image build failed: {error}\n")


if __name__ == "__main__":
    main()
