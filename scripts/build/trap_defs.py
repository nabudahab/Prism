"""Generate C and SystemVerilog RV32 trap constants from trap_causes.toml.

Run: python3 scripts/build/trap_defs.py [--check]
Reads source/contracts/trap_causes.toml and writes
firmware/include/trap_causes.h and
source/contracts/packages/trap_causes_pkg.vh. --check writes nothing and exits
with an error if either file differs from the generated text. Cause codes must
be below 0x80000000, the mcause interrupt bit."""
import argparse
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))
from scripts.build import manifests

SOURCE = ROOT / "source/contracts/trap_causes.toml"


def outputs():
    data = manifests.load(SOURCE, manifests.TRAPS)
    constants = [("INTERRUPT_BIT", 0x80000000),
                 ("CAUSE_MASK", 0x7fffffff)]
    comments = {}
    for group, comment in (
        ("exceptions", "Synchronous exception encodings; definitions do not implement trap delivery."),
        ("access_faults", "Access-fault encodings; instruction/data error propagation differs by core."),
        ("interrupts", "Machine interrupt codes: combine with INTERRUPT_BIT; source routing is separate."),
    ):
        comments[len(constants)] = comment
        for name, code in data[group].items():
            if not isinstance(code, int) or not 0 <= code < 0x80000000:
                raise ValueError(f"Invalid cause code: {name}")
            constants.append((name, code))
    notice = "Generated from source/contracts/trap_causes.toml; edit that file, then run python3 scripts/build/trap_defs.py."
    c = [f"/* {notice} */", "#ifndef PRISM_TRAP_CAUSES_H", "#define PRISM_TRAP_CAUSES_H", "#include <stdint.h>"]
    sv = [f"// {notice}", "`ifndef PRISM_TRAP_CAUSES_PKG_VH", "`define PRISM_TRAP_CAUSES_PKG_VH", "package trap_causes_pkg;"]
    for index, (name, value) in enumerate(constants):
        if index in comments:
            c += ["", f"/* {comments[index]} */"]
            sv += ["", f"  // {comments[index]}"]
        c.append(f"#define {name} UINT32_C(0x{value:08x})")
        sv.append(f"  localparam logic [31:0] {name} = 32'h{value:08x};")
    result = {
        ROOT / "firmware/include/trap_causes.h": "\n".join(c + ["#endif", ""]),
        ROOT / "source/contracts/packages/trap_causes_pkg.vh": "\n".join(sv + ["endpackage", "`endif", ""]),
    }

    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="fail if generated files are stale")
    args = parser.parse_args()
    for path, content in outputs().items():
        if args.check:
            if not path.exists() or path.read_text() != content:
                raise SystemExit(f"Stale {path.relative_to(ROOT)}; run python3 scripts/build/trap_defs.py")
        else:
            path.write_text(content)


if __name__ == "__main__":
    main()
