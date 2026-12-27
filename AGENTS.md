# Prism engineering and documentation standards

Prism is a configurable SoC and microarchitecture framework in synthesizable SystemVerilog, with simulation and FPGA targets. The supplied cores, contracts and firmware tools are RV32. Readers are people who modify or add cores, fabrics and peripherals, compose SoCs and systems, build for an FPGA and run independently built firmware.

## Start here

Before changing anything, read `README.md`, the guide that owns the topic (listed below) and the RTL, interfaces and manifests the change touches. The guides describe how readers use Prism; verify them against the code rather than copying from them.

- Tools: follow `docs/getting-started.md` (Python 3.11+, GNU Make, Verilator 5.020, a C++20 compiler, and xPack GCC 15.2.0 selected through `CROSS_COMPILE`). Run commands from the repository root; `make help` lists the verbs and the variables each accepts.
- Configuration: start from `configs/duo.toml` and `configs/system.toml`, or `configs/base.toml` for one-tile commands. Validate variants with untracked copies under `local/`, which is ignored.
- Hardware, manifest or firmware change: run `make check configs/duo.toml` and `make lint configs/duo.toml`, then `make sim` on the affected component manifest or on `configs/duo.toml`. `docs/verification.md` selects further checks: single benches and records, application simulation, Spike comparison, proofs of a core's instructions and gate-level simulation.
- Framework Python change (`scripts/`, `verification/*.py`, `tests/`): run `PYTHONPATH=.:verification python3 -m unittest discover -s tests -p 'test_*.py'`, or the affected `tests/test_*.py` module.
- CI (`.github/workflows/verification.yml`) runs the python, rtl, core-tiles, components, integration and reference groups and proves Base and Singlecycle with `make prove`'s checks; a push that changes only documentation runs the python group. The integration groups run `tests/ci_plan.py`, which places each SoC and system case on the manifests in `tests/ci.toml`; give a new case `covers` tags so it reruns where those parts differ.
- CI covers Prism's own RTL, framework and adapters. It simulates and proves a pinned upstream core or generator (SERV/QERV, Hazard3, RayFlex) only when its pin, its Prism adapter, a contract that adapter implements, its own manifest, its test program or the code that proves it changes. `[upstream]` in `tests/ci.toml` lists those paths; add an entry for each new upstream part, and keep its manifests out of the top-level `socs`.
- Full test suite: run the quick checks above locally, commit the finished piece of work, then push your feature branch and let CI run the suite on GitHub instead of using the `compute` queue. If you are on `main` or trying something disposable, push a temporary `ci/<feature>` branch and delete it, locally and on GitHub, when the run finishes. This permits pushing and deleting only `ci/` branches you created. A new push cancels the run in progress on that branch, and pushed code and logs are public. Keep Vivado builds, board tests, timing measurements and code that must stay private off CI.

Guide locations:

- `README.md`, `docs/getting-started.md`: purpose, navigation, dependencies, tools and first simulation.
- `docs/glossary.md`: the only glossary.
- `docs/configuration.md`: hardware configuration recipes, system composition and rebuild rules.
- `docs/build-system.md`, `docs/manifests.md`: how builds work, what each manifest decides, where to edit the build, commands, variables, GOAL and EFFORT; and the manifest-key reference.
- `docs/architecture.md`, `docs/interfaces.md`: architecture and hardware connection contracts.
- `docs/cores.md`, `docs/hazard3.md`, `docs/serv.md`, `docs/adding-a-core.md`: core choice, Base editing, upstream setup and core integration.
- `docs/memory.md`: maps, storage, caches, errors and fabric extension.
- `docs/peripherals.md`: timer, interrupt controller, GPIO, UART, SPI and PWM.
- `docs/i2c.md`, `docs/qspi.md`, `docs/watchdog.md`, `docs/adc.md`, `docs/dma.md`, `docs/rayflex.md`: individual peripheral guides.
- `docs/integration.md`: the add-a-peripheral PWM walkthrough.
- `docs/fpga.md`, `docs/nexys_video_quickstart.md`: platform work and the complete board path.
- `docs/firmware.md`, `docs/uart_upload.md`: independent applications, SDKs, upload and protocol reference.
- `docs/verification.md`, `docs/test-catalog.md`: checks, Spike, gate-level simulation and concise bench lookup.
- `docs/development.md`: editor setup.
- `docs/contributing.md`: framework Python tests, shared definitions and describing a change.
- `docs/roadmap.md`: the only implementation-status tables, planned work and known gaps.

## Working rules

- Treat RTL, connected interfaces, manifests, scripts, tests and observed behavior as authoritative. Existing comments and guides are claims to check, not sources.
- Read a whole module and the interfaces it connects to before describing or changing it.
- A request to implement or fix behavior authorizes the code, configuration, tests and documentation within its stated scope. A review or documentation request does not authorize behavior changes. Ask before changing anything outside the stated scope; make changes incrementally and validate each one.
- A documentation-only change preserves executable behavior, public names, parameters, hierarchy, timing and test expectations. Keep tool directives (synthesis pragmas, `verilator`/lint comments, `ASYNC_REG` attributes) byte-identical. Do not reformat unrelated code.
- Do not fix defects silently. Report each one separately with file references, evidence and remaining uncertainty.
- Leave third-party and generated files unchanged unless authorized. Change generated output by changing its generator and regenerating. Keep licences and attribution.
- Leave other people's uncommitted changes alone. If they are in your way, use a temporary detached worktree, remove it when done, and leave no branch behind. Never reset or clean the working tree to simplify a task.
- Keep changes inside this repository unless the user explicitly asks for work elsewhere.
- Name new branches for the feature, such as `feat/i2c`. Omit dates, timestamps, sprint identifiers and temporary run labels. Temporary CI branches use `ci/<feature>`.
- Do not add yourself as a co-author or contributor in commits, pull requests or other contribution metadata: no `Co-Authored-By:` trailers or tool attribution lines.

## Writing comments

Write for the reader at that location: someone reading this file to use, modify or debug it.

The measure is information density: useful, non-obvious facts per sentence. A comment earns its place by helping the reader connect the module, respect a constraint or avoid a mistake that the adjacent code does not make evident. Line count and comment percentage do not measure this. Missing explanations of complex logic and comments that restate the code both fail it.

- Explain purpose, the caller's obligations, invariants and non-obvious reasoning. Do not narrate assignments or explain syntax.
- State behavior positively. Mention a limitation only where a reader at that spot would plausibly assume otherwise, and phrase it as an obligation or invariant ("hold the request stable until ready", "completion clears only the in-service bit").
- Do not list features, coverage, ownership rules or project policy that the reader had no reason to expect. Repository-wide rules live once, in their owning guide. Link to the guide where a reader meets a hazardous boundary instead of restating it.
- Use present tense. Put migration history and repair narratives in the commit message, not in comments.
- Module headers give the role, significant parameters and ports, clock/reset assumptions, and handshake, latency or ordering constraints. Small modules get a line or two. Peripherals give a register table: offset, name, access, fields, side effects; its register and field names are the register description's names in uppercase. A header is one contiguous `//` block ending on the line directly above `module`.
- Put everything else beside the code it describes: each nonobvious FSM state and case item, each declaration whose purpose isn't clear from its name, where each flag is set and cleared, read multiplexers and write decoders, the direction of bus-side signals, and priority between updates on the same edge. `source/soc/peripherals/uart/rtl/uart.sv` is the reference.
- Interface definitions (`*_if.vh`) are the authoritative contract, including their protocol comments. Cover, as applicable: who drives each signal; when a request is valid; the completion edge; stability and backpressure; outstanding-request limits and response order; error behavior; reset, clock domain and forward progress. Modules that implement an interface refer to it rather than repeating it. When an implementation disagrees with its interface, report the discrepancy; do not redefine the contract to match one implementation.
- Pipelines and state machines: describe stall/flush ownership, priority between simultaneous events, which side effects are suppressed, and actions that must happen exactly once. Give a short state summary above a nontrivial FSM.
- Use precise event names. Capture, completion, issue, execution, writeback, retirement and external visibility are different events. Check actual behavior before calling a protocol ready/valid, atomic or pipelined.
- Explain every magic constant where it appears (`868 = 100 MHz / 115200 baud`). Annotate every hand-encoded instruction word with its assembly. Give a parameterised bench a one-line key per trial or mode.
- Packages: give the meaning of each enum value or constant whose name does not settle it, and say which constants the RTL fixes rather than leaves configurable.
- Testbench headers give the instantiated environment and stimulus, any forced signals or models, the properties checked, then `Run: <command>`. Mention a coverage limit only when the bench's own stubs or forces bound what a pass shows. `source/core_tiles/base/tb/pipeline/datapath_tb.sv` is an example.
- A comment beside a declaration is a short phrase (`// level`, `// clk edges left in the current bit`). A comment above a block is full sentences.
- A changed behavior makes its comments wrong. Update every comment, header, interface contract and guide that describes it in the same change. A stale comment is a defect.

### What to leave out

Do not write these, and remove them from the lines you change:

- Labels that repeat a name: include, import and port-group labels (`// interfaces`, `// UART package`).
- Banners, separator lines and decorative borders.
- Assignment narration (`// set busy`, `// increment count`) and `// return`-style comments.
- Commented-out code and template residue.
- Emphasis words that carry no fact: "actual", "real", "important", "note that".
- Change history: "now", "no longer", "previously", "former", "existing", "retained", "unchanged", "new", "fixed". Each needs a present-tense reason to stay ("a failed refill is retained until the next lookup" states an invariant and stays).
- Comments addressed to a reviewer or about the edit itself ("as requested", "updated per review", "added for the divider work"). Put that information in the commit message or change report.
- Lists of what a module does not support, capability disclaimers ("this is not A support") and repository rules restated per file. Capabilities live in manifest `[capabilities]`, `docs/cores.md` and `docs/roadmap.md`.

A negative statement stays only if it does one of these:

| Purpose | Example |
| --- | --- |
| States an invariant the logic keeps | "Failed refills must never become valid cache lines." "x0 never creates a dependency." |
| Prevents a plausible mistake by someone connecting or editing this code | "read_data is meaningful only with hit." "MMIO CDC alone does not synchronize interrupt signals." |
| Corrects what a name or format suggests | "Original byte address, not the aligned bus-beat address." |
| Bounds what a test's own forces or stubs prove | "AUTOMATIC=0 forces trap_ready, so natural acceptance timing is not exercised." |

Rewrite every other negative statement as what the code does or what the caller must do, or delete it.

## Code layout and readability

The reader should see the control flow from the shape of the code. `source/core_tiles/common/rtl/pipeline/units/alu.sv` is the layout reference; `source/soc/peripherals/uart/rtl/uart.sv` shows layout and comments together.

- One statement per line, and one declaration per line.
- Every `if`/`else` body and every `case` item goes on its own lines inside `begin`/`end`, with `else` on a new line after `end` and a blank line between `case` items. C follows the same structure with braces: every body, including each `switch` case body, is braced, the opening brace stays on the `if`/`switch` line, and `else` starts a new line after the closing brace.
- Indent with four spaces, no tabs. Separate logical groups (declarations by purpose, decode, state update, outputs) with one blank line.
- Name an intermediate signal for a condition used more than once or a long expression that hides intent (`legal` and `request` in `uart.sv`). Prefer it to nested ternaries and to a comment that decodes the expression.
- Use names that say what a signal holds or means. Use a `typedef enum` for FSM states. Abbreviate only as the surrounding code and the RISC-V specification already do (`csr`, `irq`, `pc`).
- New and rewritten code follows these rules; untouched code keeps its layout, and choices these rules leave open follow the surrounding file. Reformat existing code only as a separate layout change. Check it by comparing token streams with comments removed; where the change adds `begin`/`end` or braces around an existing body, confirm each pair encloses exactly that body, because a moved `end` changes grouping without changing the other tokens. Run the affected tests.

## Writing guides

- Write for a second-year computer engineering student who knows C, basic Verilog and Make and has never seen Prism. Use short declarative sentences and one name per thing.
- A task guide opens with one sentence stating its outcome, then "Before you start" containing links only, then numbered or headed steps. Each step shows the edit or command and says "Expect ...". Put general reference tables after the task steps; peripheral guides keep the section order below, with Registers before the C examples. Reference guides can consist of lookup sections.
- Use present tense, remove history and emphasis, and support behavior/ISA/timing claims with RTL and appropriate checks.
- Guides never link to or mention this file.
- State what Prism requires and does. Do not describe how external tools behave (installers, editors, vendor tools or their output); link their upstream documentation. `docs/getting-started.md` owns the dependency list.
- Do not state durations, or measurements a reader cannot reproduce with a tracked command.
- Explain why a step exists in a clause. Keep internal design narration and maintainer-only inventories out of task guides. Hardware connection obligations belong once in `docs/interfaces.md` or `docs/architecture.md`.
- Use tables for lookup, with at most four columns, short cells and understandable headers. Explain mechanisms in prose. Keep the headings and table columns of `docs/roadmap.md`; the documentation website parses them. The roadmap lists only work in progress or not started.
- Use "boot service" for the ROM program that the `boot_service` key selects and "ROM" only for its storage. Use "your SoC manifest" and "your system manifest" consistently. Avoid "object", "reader-owned", "reader-created", "selection", "declaration" and "evidence" in guide prose; schema key names stay exact.
- `docs/glossary.md` defines each Prism term in one sentence and links to the section that owns it. Standard RISC-V, FPGA and tool terms, such as hart, are links to their upstream definition. Link a term at first use in each guide instead of redefining it.
- Guides use supplied files in place: commands name `configs/duo.toml` and `configs/system.toml`, and steps edit them directly. A step that edits a supplied file may add that copying it first keeps the original; no step tells the reader to copy a file. A step that changes a shared component file, such as a fabric's stages or the memory map, ends with `git restore <file>`; a step that changes one SoC's ISA, core settings or cache settings edits the `[[tiles]]` block instead. Do not create a file per variation.
- A second SoC file is justified only for simultaneous comparisons. Name it for the changed choice, use `extends`, and include only changed keys. Supply at most one example per configuration level.
- Show complete contents and save paths for every file a step asks the reader to create, or link to the exact public section creating it. Use "Create <path> with:" before a complete code fence. A required step cannot depend on opening a repository source link.
- The board quickstart is self-contained after tool installation: it uses the supplied SoC and system manifests and includes the complete blink application. Links to configuration, firmware and upload explain the steps rather than supplying missing steps.
- Commands follow `make <verb> [<manifest>] [VARIABLE=value]`. Keep `OUTPUT` off the main path. A Make target chooses one outcome; manifests hold hardware, bench and software-contract properties. Variables hold workload, procedural limits, output location, host tools and devices.
- Guide steps use Make targets. Other commands appear only for native installation, `git restore`, application builds, PlatformIO packaging, optional experiment scripts, the trap-definition check (`scripts/build/trap_defs.py --check`), the clangd editor check and the framework Python tests.
- Keep examples consistent with the specified schemas. Describe unimplemented commands, variables and manifest keys only in `docs/roadmap.md`. Do not add per-guide status tables or validation narration; report the commands you ran in your change report.
- State interface irregularities as a concise rule the reader must follow. Do not hide couplings or imply independent choices work where the code ties them together. `docs/configuration.md` owns hardware-choice recipes and the table of required rebuild steps.
- Every peripheral guide uses these sections in order: What it does; Add it to your SoC manifest; Registers; Use it from C; Connect it to board pins; Test it. Built-in peripherals use the same layout within `docs/peripherals.md`.
- Remove internal test designs and comparison fixtures from guides. Keep component and register references that readers use. Keep implementation walkthroughs (Python file and function names, generated-file inventories, CDC implementation, reset sequencing, constraint strategy) out of task guides; state the reset, clock and timing obligations a step requires and link to `docs/interfaces.md` or `docs/architecture.md` for the full contract.
- Keep heading text "Modify the Base core" in `docs/cores.md` and "Add a memory fabric" in `docs/memory.md`; the documentation website gates sections by those names. Report every moved, renamed or deleted heading with its old file.
- Public guides omit calendar dates, commit hashes, timestamps and "checked on" notes. The pinned revisions of upstream cores are the exception. Preserve measured results, methodology, tool versions and licences. Keep working notes and maintenance records out of tracked files.
- Update the owning guides in the same change, and README navigation when a guide's location, title or purpose changes. Check local links, anchors, tutorial files and command syntax; run representative workflows where feasible. Reread every touched line for clarity, factual support and duplication.

## Design constraints for code changes

These rules govern code and configuration changes. The owning guide explains each one; do not repeat them in comments.

- Framework Python under `scripts/`, `firmware/`, `verification/` and `tests/` never names a supplied core, cache, fabric, peripheral, board, bench or configuration. Components declare what Python needs in their manifests. `tests/test_framework_genericity.py` enforces this rule.
- Each decision belongs to one layer: RTL owns microarchitecture implementation; cache component TOML owns the geometry and queue capacity values it accepts and their `[microarchitecture]` defaults, which cache RTL packages read through generated headers; core component TOML owns the default ISA, the microarchitecture values it accepts and their defaults, consumed through generated package headers; component TOML also owns sources, entry points, interfaces and capabilities; SoC TOML `[[tiles]]` blocks own each tile's core, ISA, core settings, caches and cache settings; tile TOML describes the tile that a component's benches or proofs run in; SoC TOML also selects the fabric, memories, peripherals, memory-map file, boot service and analysis clock (`target_clock_mhz`); the memory-map TOML owns addresses, sizes and interrupt identities; system TOML owns multi-SoC composition, clocks, logical routes and board binding; Python implements the framework and optional experiment scripts; platform manifests, XDC and board adapters own devices, pads and clock primitives; firmware projects own application builds. Do not duplicate a decision in another layer or add a central registry.
- Declare each fact once, at the lowest level where it is always true: if reusing the part elsewhere would keep the fact, it belongs to that part. The extensions and settings a core can build belong to the core, with defaults for them, and the ISA and settings a chip uses belong to its SoC manifest; register layout and clock limits belong to the device, addresses to the SoC's memory map, pins, oscillator and programming cable to the board, and clock rates to the system. Derive the fact everywhere else; do not ask for it in a variable, guess a default, or repeat it in a script, constraint file, C source or guide.
- A Make variable selects something about one run or one desk, such as the serial port, the tool or the effort. It never overrides a manifest fact.
- When a configuration works only after the user types a particular value, add the missing manifest key instead of documenting the value.
- When a vendor file must repeat a manifest fact, generate it or add a test that compares the two.
- Reject unknown manifest keys, including keys inside component-defined tables.
- Component manifests sit at the component root, with RTL under `rtl/` and manifest-relative paths. Declare entry points and interfaces explicitly; do not infer them from names. Share identical sources through dependencies instead of copying them.
- Peripheral RTL is board-independent. Boards differ only in platform adapters and routing. Each peripheral is one module attached directly to `mmio_if`, named after the device (`uart`, not `uart_mmio`); its register description is the `[[registers]]` array in its component manifest.
- Clocks are named `clk` and asynchronous active-low resets `n_rst` (`<domain>_clk`/`<domain>_n_rst` for other domains). Upstream third-party port names and board pad names stay as they are.
- System composition validates directions, widths, clock domains, drivers and resources, and rejects a request it cannot realize instead of changing the requested hardware.
- One memory-map declaration per SoC is the source for derived RTL, headers, linker scripts and tests.
- Capabilities in manifests describe implemented behavior, reviewed from the RTL rather than from MISA bits or interface wires.
- FPGA builds do not embed application firmware. Applications are built with Make or PlatformIO and uploaded at runtime. Distributable SDKs are derived from repository sources.
- Upstream RTL such as Hazard3 and SERV comes from a pinned source. Prism-owned pin and checksum metadata stays beside its integration component, and the pinned source is never edited. Generated build copies are byte-identical, except that a tile array or system with several different upstream trees compiles each tree after the first from a preprocessed copy whose design units have a prefix.
- Maintained RTL, testbenches and `verification/programs` are public inputs; do not hide them with blanket ignore rules. Generated output and personal tooling stay out of source selection.
- Each module has one testbench, named after it (`dcache_tb.sv` for `dcache`), and each testbench tests one module. The bench covers every configuration and parameter value the module supports, using parameterised trials where elaboration differs. Scenarios, programs, ISA profiles, manifests and multi-instance arrangements of the module are cases inside its bench: a named block with its own DUT instances and fixture, with a `CASE` or `PROGRAM` parameter only when the case needs runner-supplied inputs. Each case of a multi-case bench lives in its own included file named `<bench>_<case>.svh`; the bench top holds shared fixtures, result reporting and case dispatch. Add a case to the module's bench instead of creating a feature, profile or scenario bench such as `dual_gpio_tb.sv` or `rv32e_tb.sv`. Modules that surround the DUT in a case are its environment and are tested in their own benches. A behavior that only several modules produce together is a case in the bench of the assembly that owns it (`core_tile_tb.sv` for a tile, `system_tb.sv` for a SoC), not a bench that gathers those modules for one feature. A case that every implementation of an interface must pass is one case file that each implementing module's bench includes; a case file has no top module, and its `Run:` line names its bench. A runner selects a tracked bench, its case and its parameters, and generates only the port bindings of a generated DUT; framework Python tests may write probe benches that check the framework itself.
- Add a tracked example manifest only when a feature needs one; validate other variants with untracked copies under `local/`.
- Framework Python under `scripts/`, `verification/` and `tests/` targets Python 3.11 and the standard library. A framework behavior change adds or updates a `tests/test_*.py` test.
- For new RTL, prefer `always_ff`/`always_comb`, explicit widths and consistent four-state semantics.

## Verification and completion

Verification must distinguish required behavior from implementation choices.

- Shared checks accept implementations that satisfy the selected architecture, public interfaces and configuration. Register placement, pipeline depth, internal state encoding, hierarchy, memory primitives, cache geometry, hit counts and execution schedules are implementation choices, not universal correctness requirements.
- A test of a named implementation may check its stated algorithm or performance. Select it for that implementation; a module testbench's location alone does not justify a restriction. Replacement-policy tests apply only to caches that declare that policy.
- Check a module's microarchitectural behavior only in that module's own bench (`dcache_tb` may check its hit and miss counts). Benches above it check architectural results, because the surrounding modules change that behavior: a datapath-side MSHR can change a data cache's hit counts without changing the cache.
- Justify a new or strengthened check in the change report: identify its requirement, its source and valid alternatives it would reject. Existing RTL, tests or saved outputs alone do not establish a framework-wide requirement. Do not impose an implementation choice through shared interface comments, manifest validation or build scripts without a compatibility reason.
- Timing, resource and performance checks enforce an explicitly selected target or the stated goal of a specific implementation. Report an unmet target separately from a correctness failure. A SoC may use any implemented storage technology, including a construction with no FPGA block RAM.
- An intentional implementation change may change or remove implementation-specific tests. Do not restore an obsolete implementation solely to satisfy its tests. Frozen internal traces establish equivalence to their reference, not independent correctness.
- Cache geometry experiments belong in a SoC manifest's `[[tiles]]` block. Packages read the requested geometry from the generated header and derive their types from it. Shared tests derive stimulus from that geometry; a fixture restriction is a verification limitation, not an incorrect cache.
- Architectural register checks verify the registers visible to software. They do not prescribe physical storage or flip-flop counts. Diagnostics name the relevant source file and report the expected and observed architectural values.
- Review findings distinguish incorrect behavior, unmet explicit targets, implementation-specific differences and verification limitations. A missing or inapplicable check does not establish incorrect execution.

- Choose checks in proportion to the change. Validate configuration (dependencies, interfaces, address overlap, routing, clocks) before running expensive tools.
- For a comment-only change, confirm the code tokens are unchanged after stripping comments, and the tool directives are intact.
- A test that edits source text by string replacement asserts that each anchor is present, so a layout change can't make it test a different program silently.
- Check local links, tutorial paths and command syntax, and run representative workflows where feasible.
- For a new core, compare its retirement stream against Spike where applicable (`docs/verification.md`).
- Report the areas changed, the validation run, limitations and unresolved defects, with file references. List failed, skipped and unrun checks separately; component tests print `SKIP` for a bench or runner whose optional tool (Vivado, Spike, the pinned Hazard3 source) is missing, and a missing required tool stops the run.
- For long multi-step work, keep a short checkpoint (scope, done, remaining, artifact paths) in an untracked, ignored file. On recovery, read it and inspect existing changes before continuing.
- When delegating, prefer independent read-only investigations before assigning non-overlapping edits. The parent owns consistency and final validation.

Before handing off, reread every comment and guide line you wrote or touched.

For comments:

1. Does it tell the reader something the adjacent code does not? If not, delete it.
2. Is it beside the code it describes, or in the header only if it is role, parameters, ports, clock/reset, handshake or the register table?
3. Does every `if`/`else`/`case` body you wrote follow the layout rules, with one statement and one declaration per line?

For guides:

4. Can the intended reader finish the task from the prerequisites, complete file contents, commands, expected results and links given?

For both:

5. Is it present tense, with no history, emphasis or note to a reviewer?
6. Is each negative statement one of the four kept kinds above?
7. Was it checked against the RTL, scripts or observed behavior, not copied from an older comment or guide?
8. Are the comments and guides that describe changed behavior updated?
