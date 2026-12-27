# Contribute a change

You will run the checks your change needs, place a new bench or SoC case where the suite and CI find it, and describe the result.

## Before you start

- [Check a hardware change](https://github.com/nabudahab/Prism/blob/main/docs/verification.md)
- [Set up your editor](https://github.com/nabudahab/Prism/blob/main/docs/development.md)
- [Architecture](https://github.com/nabudahab/Prism/blob/main/docs/architecture.md)
- [Known issues](https://github.com/nabudahab/Prism/blob/main/docs/roadmap.md#known-issues)

## 1. Check the hardware

For a change to RTL, a manifest or firmware, follow [Check a hardware change](https://github.com/nabudahab/Prism/blob/main/docs/verification.md): check and lint `configs/duo.toml`, run the suite of the component you changed, then run the suite of `configs/duo.toml`.
[Which check for which change](https://github.com/nabudahab/Prism/blob/main/docs/verification.md#which-check-for-which-change) adds the checks that your kind of change needs.
Expect `PASS sim` with the manifest's path at the end of each suite.

## 2. Add a bench for a new module

Each module has one bench, named after it, that tests only that module: `uart_tb.sv` tests `uart`.
Put the bench in a `tb/` directory beside the component's `rtl/` directory. Name that directory in the component manifest's `test_dirs` and the bench in its `unit_tests`, so the component's suite runs it. The UART's manifest, `source/soc/peripherals/uart/component.toml`, declares:

```toml
test_dirs = ["tb"]
unit_tests = ["uart_tb"]
```

Run the component's suite, here the UART's:

```sh
make sim source/soc/peripherals/uart/component.toml
```

Expect `PASS uart_tb` and `PASS sim` with the manifest's path.
Scenarios, parameter values and programs for that module are cases in the bench's case table, `<bench>.toml` beside it ([Change a case](https://github.com/nabudahab/Prism/blob/main/docs/verification.md#change-a-case)).
A module without a bench of its own appears in a SoC suite's output as `WARN no dedicated bench for module <name>`, and the summary counts it ([Read the summary](https://github.com/nabudahab/Prism/blob/main/docs/verification.md#read-the-summary)).
List the component's C examples in `examples`, so the suite compiles them.
Use a `[[test_runners]]` entry ([shared component keys](https://github.com/nabudahab/Prism/blob/main/docs/manifests.md#shared-component-keys)) only for a step that needs another tool; hardware checks stay in the bench.

## 3. Tag a new SoC case

A behavior that only the whole SoC shows is a case in `testbench/soc/system_tb.toml` or `testbench/soc/soc_peripherals_tb.toml`.
Give the case `when` conditions for the hardware it needs and `covers` tags for the parts it checks: `tile`, `fabric`, `coherent`, `fabric_masters`, a `[components]` slot such as `ram`, or a bench role such as `uart` ([case keys](https://github.com/nabudahab/Prism/blob/main/docs/manifests.md#bench)).
The coverage inventory reads these tags, so a part that no applicable case tags appears as `WARN no applicable SoC case declares coverage of <part>`.

CI runs the SoC and system cases on the manifests listed in [`tests/ci.toml`](https://github.com/nabudahab/Prism/blob/main/tests/ci.toml).
Its planner, `tests/ci_plan.py`, runs each case on the first listed SoC manifest where the case applies.
On a SoC with external RAM, a bench that sets `runner.external_memory_cases` runs only the cases whose `case` selector it lists.
It runs the case again on a later manifest only when that manifest installs a different implementation of a part the case covers.
CI fails its plan when a case applies to no listed manifest, or when a listed manifest adds no run.
CI groups cases by manifest, bench, `case` value and parameters so they can share a [compiled model](build-system.md#output-locations).
Each case runs with its own inputs and checks.
The manifests under `[upstream]` run only when a path listed for that part changes, so run a case that applies only to them yourself.
Run the new case with `make sim configs/duo.toml CASE=<name>`, or on `configs/base.toml` for a case that needs one [hart](https://docs.riscv.org/reference/isa/v20260120/unpriv/intro.html#risc-v-software-execution-environments-and-harts), and expect `PASS <bench> case=<name>`.
To check its tags, run the same manifest with `COVERS=<tag>` for each tag, and expect that `PASS` line after the part's own checks.

## 4. Run the framework Python tests

For a change under `scripts/`, `firmware/`, `verification/` or `tests/`, run the framework tests from the repository root:

```sh
PYTHONPATH=.:verification python3 -m unittest discover -s tests -p 'test_*.py'
```

Expect [unittest](https://docs.python.org/3/library/unittest.html) to report that every test passed.
Framework Python targets Python 3.11 and its standard library. A change in framework behavior adds or updates a `tests/test_*.py` test.
`tests/test_framework_genericity.py` checks that framework code names no supplied core, cache, fabric, peripheral, board, bench or configuration; a component declares what Python needs in its manifest.

## 5. Check the trap definitions

Trap cause codes live in `source/contracts/trap_causes.toml`. `scripts/build/trap_defs.py` generates `firmware/include/trap_causes.h` and `source/contracts/packages/trap_causes_pkg.vh` from it.
After you edit the TOML file, run the generator without `--check` to rewrite both files, then check them:

```sh
python3 scripts/build/trap_defs.py --check
```

Expect no output and exit status 0. A stale file prints `Stale <file>; run python3 scripts/build/trap_defs.py`.

## 6. Describe the result

In the description of your change, list the areas you changed and each command you ran with its result.
List failed, skipped and unrun checks separately; the suite summary repeats every `SKIP` line the suite printed, with its reason.
For a defect, give the exact command that reproduces it, and check [known issues](https://github.com/nabudahab/Prism/blob/main/docs/roadmap.md#known-issues) before you report it.
Update the guide that owns a behavior or workflow in the same change; [README](https://github.com/nabudahab/Prism/blob/main/README.md) lists the guides.
