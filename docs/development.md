# Set up your editor

You will generate the files that let your editor's language servers resolve Prism's SystemVerilog packages and your firmware's headers.

## Before you start

- [Tools](getting-started.md)
- [Firmware applications](firmware.md)
- [Glossary](glossary.md)

## 1. Prepare SystemVerilog editing

Prism generates settings for [slang-server](https://hudson-trading.github.io/slang-server/), a SystemVerilog language server.
Install it with your editor's integration: the [Zed Verilog extension](https://zed.dev/extensions/verilog), or the [slang-server installation](https://hudson-trading.github.io/slang-server/start/installing/) steps for VS Code.

From the repository root, generate the settings for your SoC:

```sh
make editor-sv configs/duo.toml
```

Expect `SystemVerilog editor: duo -> ` followed by the path of `.slang/server.json`, then a reminder to restart Zed's language server.
The command prepares your SoC's generated headers and writes `.slang/server.json` in the [slang-server configuration format](https://hudson-trading.github.io/slang-server/start/config/).
The file holds the include paths of the components your SoC selects, under `flags`, and their source directories, under `index`.
One SoC is active at a time, because two cores can define packages with the same names.
`make editor-sv` rewrites `.slang/server.json` each time, so keep personal settings out of it.

The command also saves the manifest's path in `.slang/local/soc.json`.
If you use Zed and want restarting slang-server to repeat this preparation automatically, configure Zed's `lsp.slang.binary` in your local `.zed/settings.json` (gitignored) to run `python3 scripts/editor_sv.py --serve`.
The launcher runs the executable in `PRISM_SLANG_SERVER` when that variable is set, then `slang-server` on `PATH`, then a server that Zed has downloaded.
To choose a server binary, set `PRISM_SLANG_SERVER` to its path in Zed's `lsp.slang.binary.env` settings.

Run `make editor-sv` again after you change your SoC manifest, one of its components, the ISA or the checkout location, or after `make clean`.
With the Zed launcher configured, restarting the SystemVerilog language server repeats the preparation.

## 2. Prepare C and C++ editing

`make sdk` writes the editor files of a firmware application. For the application in `local/blink`:

```sh
make sdk configs/system.toml OUTPUT_DIR=local/blink
```

Expect `SDK:` with the application directory, its core and its `-march` value.
The directory then holds `compile_commands.json`, with the compiler flags, ISA and generated header paths of each source; `.clangd`, which sets clangd's RISC-V target; and `.vscode/c_cpp_properties.json`, which points VS Code's C/C++ extension at the same database.
Open `local/blink` as its own editor project.
Rerun the command after a hardware change to refresh the SDK and the database; [firmware](firmware.md#1-build-and-upload-an-application) covers building and uploading.

For the C programs in this repository, such as `benchmarks/`, building a program writes its compile command into the root `compile_commands.json`:

```sh
make sim configs/base.toml PROGRAM=benchmarks/binary_search.c
```

Expect `PASS system_tb case=binary_search` and an entry for `benchmarks/binary_search.c` in `compile_commands.json` at the repository root, with that SoC's ISA flags and generated memory-header path.
At the root, the checked-in `.clangd` sets clangd's RISC-V target for firmware sources; if you use VS Code's C/C++ extension, point your local `.vscode/c_cpp_properties.json` (gitignored) at `${workspaceFolder}/compile_commands.json`.
[clangd's compile-commands reference](https://clangd.llvm.org/design/compile-commands) and the [VS Code C/C++ settings reference](https://code.visualstudio.com/docs/cpp/customize-cpp-settings) describe how each reads it.

For assembly, `.asm-lsp.toml` sets [asm-lsp](https://github.com/bergercookie/asm-lsp#optional-configure-via-asm-lsptoml)'s instruction set to RISC-V and turns off its default diagnostics; check assembly with a build.
Tool locations such as `CROSS_COMPILE`, `VERILATOR` and `SPIKE_ROOT` are [environment variables](build-system.md#environment).

## 3. Check the C editor setup

Run clangd's check on the application's main source. If `clangd` is not on your `PATH`, use the full path of the copy your editor installed:

```sh
clangd --check=local/blink/main.c --compile-commands-dir=local/blink
```

Expect the command to exit with status 0. [clangd troubleshooting](https://clangd.llvm.org/troubleshooting) explains its output.
