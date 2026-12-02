"""Generate deterministic RV32 assembly fixtures for differential execution.

Run: python3 verification/generate_stress.py SEED [--length N --output DIR]
Writes stress_seed_NNNN.asm with seeded ALU, control-flow and aligned memory
operations. The case runner generates stress programs with generate_program().
The program ends with masked WFI; the runner compares execution against Spike."""
from pathlib import Path
import random


def generate_program(seed: int, length: int, directory: Path, march: str) -> Path:
    from scripts.build.isa import parse

    # RV32I uses x0..x15 for random operands. On RV32E, reserve the last two
    # registers for the data base and JALR scratch so random writes preserve them.
    data_register, jump_register = (15, 14) if parse(march)[0] == 'e' else (28, 27)
    operand_count = min(16, data_register, jump_register)
    rng = random.Random(seed)
    # Exercise signed limits, all ones and a distinctive nonuniform bit pattern.
    edges = [0, 1, 0xffffffff, 0x80000000, 0x7fffffff, 0xdeadbeef]
    lines = [f"# Generated seed {seed}; regenerate with verification/generate_stress.py.",
             f"la x{data_register}, stress_data"]
    # x0 participates as an operand and destination but always reads as zero.
    for index in range(1, operand_count):
        lines.append(f"li x{index}, 0x{rng.choice(edges + [rng.getrandbits(32)]):08x}")

    def reg():
        return f"x{rng.randrange(operand_count)}"

    def alu():
        rd, a, b = reg(), reg(), reg()
        if rng.randrange(2):
            op = rng.choice(("add", "sub", "xor", "or", "and", "sll", "srl", "sra", "slt", "sltu"))
            return f"{op} {rd}, {a}, {b}"
        op = rng.choice(("addi", "xori", "ori", "andi", "slti", "sltiu", "slli", "srli", "srai"))
        immediate = rng.randrange(32) if op in ("slli", "srli", "srai") else rng.randrange(-2048, 2048)
        return f"{op} {rd}, {a}, {immediate}"

    # Each control transfer stays forward so the generated program reaches
    # its terminal WFI for every seed. The weights favor arithmetic.
    for index in range(length):
        choice = rng.randrange(100)
        label = f"target_{index}"
        if choice < 55:
            lines.append(alu())
        elif choice < 65:
            lines.append(f"{rng.choice(('lui', 'auipc'))} {reg()}, 0x{rng.randrange(1 << 20):x}")
        elif choice < 85:
            lines.append(f"{rng.choice(('lw', 'sw'))} {reg()}, {4 * rng.randrange(256)}(x{data_register})")
        elif choice < 95:
            op = rng.choice(("beq", "bne", "blt", "bge", "bltu", "bgeu"))
            lines += [f"{op} {reg()}, {reg()}, {label}", alu(), alu(), f"{label}:"]
        else:
            dest = reg()
            if rng.randrange(2):
                lines += [f"jal {dest}, {label}"]
            else:
                # The scratch value makes JALR's sum label + 1, so the
                # hardware must clear bit 0 to land on label.
                offset = rng.choice((-8, -4, 0, 4, 8))
                scratch = f"x{jump_register}"
                lines += [f"la {scratch}, {label}", f"addi {scratch}, {scratch}, {1 - offset}",
                          f"jalr {dest}, {offset}({scratch})"]
            lines += [alu(), alu(), f"{label}:", f"addi {reg()}, {dest}, 3"]
    # Place a 256-word data window at offset 16 KiB, after the instructions.
    lines += ["csrwi mie, 0", "wfi", ".org 0x4000", "stress_data:"]
    lines += [f".word 0x{rng.getrandbits(32):08x}" for _ in range(256)]
    directory.mkdir(parents=True, exist_ok=True)
    path = directory / f"stress_seed_{seed:04d}.asm"
    path.write_text("\n".join(lines) + "\n")
    return path


if __name__ == "__main__":
    import argparse
    import sys

    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    from scripts.build.layout import Layout

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("seed", type=int)
    parser.add_argument("--length", type=int, default=256)
    parser.add_argument("--output", type=Path, default=Path("build/verify/generated"))
    args = parser.parse_args()
    print(generate_program(args.seed, args.length, args.output, Layout().software_target['compiler']['march']))
