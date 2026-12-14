"""Generate RV32 random instruction programs with llvm-snippy for differential verification.

Run standalone:
  python3 verification/generate_snippy.py SEED [--length N --output DIR --march MARCH]

Integration points in Prism:
  - Mirrors verification/generate_stress.py:generate_program().
  - Hook into scripts/build/bench_cases.py beside the `stress_seed` branch.
  - Terminates with `csrwi mie, 0; wfi` so Verilator and Spike agree on completion.
"""

from __future__ import annotations

import argparse
import shutil
import subprocess
from pathlib import Path


def march_to_snippy_mattr(march: str) -> str:
    """Translate a Prism GCC march string (e.g. 'rv32imac_zicsr_zifencei')
    into an llvm-snippy `-mattr=...` feature list (e.g. '+m,+a,+c,+zicsr,+zifencei').

    TODO (user exercise):
      - Reuse scripts/build/isa.py:parse() to extract the base ISA ('i' vs 'e')
        and enabled extensions.
      - Return a comma-separated LLVM mattr string.
    """
    raise NotImplementedError("TODO: convert Prism march string to LLVM -mattr list")


def wrap_snippy_assembly(raw_asm: str, seed: int) -> str:
    """Wrap llvm-snippy's emitted assembly with Prism's WFI completion epilogue.

    TODO (user exercise):
      - Ensure the program terminates with `csrwi mie, 0` followed by `wfi`
        so Prism's simulation bench and Spike reference stop cleanly.
    """
    raise NotImplementedError("TODO: wrap snippy assembly with Prism's WFI epilogue")


def generate_program(
    seed: int,
    length: int,
    directory: Path,
    march: str,
    yaml_config: Path = Path("verification/snippy/rv32i.yaml"),
    snippy_bin: str = "llvm-snippy",
) -> Path:
    """Invoke llvm-snippy and write a Prism-compatible `.asm` file.

    TODO (user exercise):
      1. Check `shutil.which(snippy_bin)` and raise FileNotFoundError if missing.
      2. Invoke `llvm-snippy` with `-mtriple=riscv32-unknown-elf`,
         `-mattr=<march_to_snippy_mattr(march)>`, `-num-instrs=<length>`,
         `-seed=<seed>`, `-model-plugin=None`, and `<yaml_config>`.
      3. Pass the emitted assembly through `wrap_snippy_assembly()` and write
         `directory / f"snippy_seed_{seed:04d}.asm"`.
      4. Return the written Path.
    """
    if shutil.which(snippy_bin) is None:
        raise FileNotFoundError(
            f"{snippy_bin!r} not found on PATH. "
            "Build or install it from https://github.com/syntacore/snippy"
        )

    directory.mkdir(parents=True, exist_ok=True)
    out_path = directory / f"snippy_seed_{seed:04d}.asm"
    _ = (seed, length, march, yaml_config, subprocess, out_path)
    raise NotImplementedError("TODO: invoke llvm-snippy and write Prism .asm")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("seed", type=int)
    parser.add_argument("--length", type=int, default=200)
    parser.add_argument("--output", type=Path, default=Path("build/verify/snippy"))
    parser.add_argument("--march", default="rv32imac_zicsr_zifencei")
    parser.add_argument("--yaml", type=Path, default=Path("verification/snippy/rv32i.yaml"))
    args = parser.parse_args()
    print(generate_program(args.seed, args.length, args.output, args.march, args.yaml))
