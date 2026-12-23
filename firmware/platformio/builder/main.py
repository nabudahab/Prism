"""PlatformIO build and upload script for Prism RAM applications.

Generated applications consume their hardware-derived custom_target snapshot.
Standalone map/ISA/hart-count inputs also support software packaging and verification.
Upload sends the ELF through scripts/uart_upload.py to the PBL3 boot service.
"""
from pathlib import Path
import json
import os
import shutil
import subprocess
import sys

from SCons.Script import AlwaysBuild, Builder, COMMAND_LINE_TARGETS, Default, DefaultEnvironment

env = DefaultEnvironment()
project = Path(env.subst("$PROJECT_DIR"))


def project_path(option, default=None):
    value = env.GetProjectOption(option, default)
    if not value:
        raise ValueError(f"Set {option} in platformio.ini")
    path = Path(os.path.expandvars(os.path.expanduser(value)))
    return (project / path).resolve() if not path.is_absolute() else path.resolve()


if sys.version_info < (3, 11):
    raise RuntimeError("Prism's SDK requires PlatformIO running on Python 3.11 or newer")
platform = env.PioPlatform()
platform_root = Path(platform.get_dir()).resolve()
root = platform_root / "sdk"
if not (root / "scripts/software_target.py").is_file():
    # Source-tree development uses canonical files. The release assembler puts
    # those same sources under sdk/ so an installed package needs no checkout.
    root = platform_root.parents[1]
    if not (root / "scripts/software_target.py").is_file():
        raise RuntimeError("Incomplete Prism platform package: missing sdk/scripts/software_target.py; "
                           "install a release archive or use the complete Prism source checkout")
# The checkout has a scoped .clangd already. Standalone projects need this
# target hint too; never overwrite an application's existing editor policy.
clangd_config = project / '.clangd'
if not project.is_relative_to(root) and not clangd_config.exists():
    shutil.copyfile(platform_root / 'clangd.yaml', clangd_config)
soc = env.GetProjectOption("custom_soc", "")
hart_count = env.GetProjectOption("custom_hart_count", "")
# A SoC manifest or an exported target fixes these options, so a second value has no effect.
if soc or env.GetProjectOption("custom_target", ""):
    source = "exported target" if env.GetProjectOption("custom_target", "") else "SoC manifest"
    repeated = [name for name in ("custom_soc", "custom_march", "custom_abi", "custom_memory_map",
                                  "custom_hart_count", "custom_runtime")
                if env.GetProjectOption(name, "") and not (source == "SoC manifest" and name == "custom_soc")]
    if repeated:
        raise ValueError(f"The {source} supplies the ISA, ABI, map, hart count and runtime; remove "
                         + ", ".join(repeated))
if env.GetProjectOption("custom_target", ""):
    generated = project_path("custom_target")
else:
    generated = Path(env.subst("$BUILD_DIR")) / "generated"
    generated.mkdir(parents=True, exist_ok=True)
    command = [sys.executable, str(root / "scripts/software_target.py"), "--output", str(generated)]
    # custom_soc names the SoC manifest a bitstream was built from; it supplies
    # the ISA, ABI, map, hart count and runtime, and needs a Prism checkout.
    if soc:
        command += ["--soc", str(project_path("custom_soc"))]
    else:
        march = env.GetProjectOption("custom_march")
        if not march:
            raise ValueError("Set custom_soc to a SoC manifest, or custom_march to the application's RISC-V ISA")
        command += ["--memory-map", str(project_path("custom_memory_map")), "--march", march]
        # Without custom_abi the exporter derives the ABI from the ISA (ilp32e for RV32E).
        if env.GetProjectOption("custom_abi", ""):
            command += ["--abi", env.GetProjectOption("custom_abi")]
        if hart_count:
            command += ["--hart-count", str(hart_count)]
        runtime = env.GetProjectOption("custom_runtime", "")
        if runtime:
            command += ["--runtime", str(project_path("custom_runtime"))]
    subprocess.run(command, check=True)
sys.path.insert(0, str(root))
from scripts.software_target import read_target

target_path = generated / "software-target.json"
target = read_target(target_path)
march = target['compiler']['march']
abi = target['compiler']['abi']

prefix = os.environ.get("CROSS_COMPILE", "")
if not prefix:
    package = platform.get_package_dir("toolchain-riscv-xpack")
    if not package:
        raise RuntimeError("PlatformIO did not install the pinned toolchain-riscv-xpack package")
    # Package builds use one of these conventional RISC-V GNU prefixes.
    # Use the package's own executable rather than a host PATH entry.
    for candidate in ("riscv-none-elf-", "riscv64-unknown-elf-", "riscv32-unknown-elf-"):
        path = Path(package) / "bin" / candidate
        if shutil.which(str(path) + "gcc"):
            prefix = str(path)
            break
    else:
        raise RuntimeError(f"No supported RISC-V GNU compiler found in {package}")
tools = {}
for variable, suffix in (("CC", "gcc"), ("CXX", "g++"), ("AR", "ar"),
                         ("RANLIB", "ranlib"), ("OBJCOPY", "objcopy"), ("SIZE", "size")):
    executable = shutil.which(prefix + suffix)
    if not executable:
        raise ValueError(f"Missing tool {prefix + suffix}: put the bare-metal toolchain on PATH "
                         "or set CROSS_COMPILE")
    tools[variable] = executable
arch_flags = [f"-march={march}", f"-mabi={abi}", "-mno-relax"]
# Every hart runs march. PRISM_HART<n>_MARCH names hart n's own ISA for code
# that an extra script builds for one hart; prism_harts.h has the same names.
env.Replace(**{f"PRISM_HART{hart['hart']}_MARCH": hart['march'] for hart in target.get('harts', [])})
env.Replace(**tools, AS=tools["CC"], LINK=tools["CXX"], PROGNAME="firmware", PROGSUFFIX=".elf",
            LDSCRIPT_PATH=str(generated / "linker.ld"), UPLOAD_PROTOCOL="custom")
env.Append(
    CCFLAGS=arch_flags + ["-Os", "-ffreestanding", "-fno-builtin", "-fno-pic",
                          "-fno-stack-protector", "-msmall-data-limit=0",
                          "-fno-unwind-tables", "-fno-asynchronous-unwind-tables"],
    CXXFLAGS=["-fno-exceptions", "-fno-rtti", "-fno-threadsafe-statics"],
    ASFLAGS=arch_flags,
    ASPPFLAGS=arch_flags,
    CPPPATH=[str(generated)],
    LINKFLAGS=arch_flags + ["-nostdlib", "-nostartfiles", "-Wl,--no-relax",
                            "-L" + str(generated)],
    LIBS=["c", "gcc"],  # GCC calls memcpy and memset for large copies and initializers.
    BUILDERS={"ElfToBin": Builder(action='"$OBJCOPY" -O binary --gap-fill=0 $SOURCE $TARGET',
                                  suffix=".bin")},
)
# Record SCons' per-source commands, including project and library flags.
# PlatformIO installs the same emitter itself for its explicit compiledb target.
if 'compiledb' not in COMMAND_LINE_TARGETS:
    env.Tool('compilation_db')
env.Replace(COMPILATIONDB_USE_ABSPATH=True)
# Link target runtime objects alongside application sources discovered by PlatformIO.
for source in target['runtime'].get('sources', []):
    source_path = Path(source)
    if not source_path.is_absolute():
        source_path = generated / source_path
    runtime_object = Path(env.subst("$BUILD_DIR")) / 'runtime' / (source_path.name + '.o')
    env.Append(PIOBUILDFILES=env.Object(str(runtime_object), str(source_path)))
program = env.BuildProgram()
# A map or runtime change can require a relink without changing any object.
env.Depends(program, [str(generated / "memory.ld"), str(generated / "runtime.ld"),
                      str(generated / "linker.ld")])
binary = env.ElfToBin(str(Path(env.subst("$BUILD_DIR")) / "firmware"), program)


def upload_firmware(source, target, env):
    port = env.subst("$UPLOAD_PORT")
    if not port:
        print("Set upload_port or pass pio run -t upload --upload-port DEVICE", file=sys.stderr)
        return 1
    baud = env.GetProjectOption("upload_speed", None)
    command = [sys.executable, str(root / "scripts/uart_upload.py"),
               "--software-target", str(target_path), "--port", port,
               "--image", str(source[0])]
    if baud is not None:
        command += ["--baud", str(baud)]
    return subprocess.call(command)


env.Replace(UPLOADCMD=upload_firmware)
upload = env.Alias("upload", program, env.VerboseAction("$UPLOADCMD", "Uploading through Prism UART loader"))
AlwaysBuild(upload)
if 'compiledb' not in COMMAND_LINE_TARGETS:
    database = env.CompilationDatabase(str(project / 'compile_commands.json'))

    def publish_editor_database(source, target, env):
        from scripts.compile_commands import publish
        publish(json.loads(Path(str(target[0])).read_text()))

    env.AddPostAction(database, publish_editor_database)
    Default(program, binary, database)
else:
    Default(program, binary)
