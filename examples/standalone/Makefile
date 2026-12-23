# Copy this project and set PRISM_ROOT. Set SOC to the SoC manifest your
# bitstream was built from, such as SOC=configs/duo.toml (relative to PRISM_ROOT),
# to build for its ISA, ABI, memory map and hart count. Without SOC the build
# targets MARCH on MEMORY_MAP with one hart; the ABI follows from MARCH unless
# ABI names one.
.DEFAULT_GOAL := all
PRISM_ROOT ?= $(abspath ../..)
SOC ?=
MEMORY_MAP ?= $(PRISM_ROOT)/source/soc/memory.toml
RUNTIME ?= $(PRISM_ROOT)/boot/runtime.toml
MARCH ?= rv32i_zicsr_zifencei
ABI ?=
GENERATED := build/generated

ifneq ($(SOC),)
TARGET_OPTIONS = --soc "$(if $(filter /%,$(SOC)),$(SOC),$(PRISM_ROOT)/$(SOC))"
else
TARGET_OPTIONS = --memory-map "$(MEMORY_MAP)" --march "$(MARCH)" $(if $(ABI),--abi "$(ABI)") --runtime "$(RUNTIME)"
endif
# The exported compiler.mk sets PRISM_MARCH and PRISM_ABI, so both modes
# compile for the target.
TARGET_FLAGS = -march=$(PRISM_MARCH) -mabi=$(PRISM_ABI)

CROSS_COMPILE ?= riscv-none-elf-
CC = $(CROSS_COMPILE)gcc
OBJCOPY = $(CROSS_COMPILE)objcopy
CPPFLAGS += -I$(GENERATED)
CFLAGS ?= -Os -ffreestanding -fno-builtin -fno-pic -fno-stack-protector \
          -msmall-data-limit=0 -mno-relax -fno-unwind-tables -fno-asynchronous-unwind-tables
LDFLAGS += -nostdlib -nostartfiles -Wl,--no-relax -L$(GENERATED) -T$(GENERATED)/linker.ld
SOURCES := $(wildcard *.c *.S)
OBJECTS := $(addprefix build/,$(addsuffix .o,$(SOURCES)))

.PHONY: all upload clean FORCE
all: build/program.elf build/program.bin compile_commands.json

# Every build runs the exporter, which rewrites only files whose content
# changes, so an unchanged target leaves compiler.mk and the generated headers
# alone. Objects depend on those headers through their .d files.
# software-target.json changes with the ISA, map or runtime and relinks the
# program.
$(GENERATED)/compiler.mk: FORCE
	python3 $(PRISM_ROOT)/scripts/software_target.py $(TARGET_OPTIONS) --output $(GENERATED)

$(GENERATED)/software-target.json: $(GENERATED)/compiler.mk ;

# Make rereads this Makefile when the exporter creates or changes compiler.mk.
# Goals after clean in the same run would miss the generated files it deletes,
# so clean runs alone, without an export.
ifeq ($(filter clean,$(MAKECMDGOALS)),)
include $(GENERATED)/compiler.mk
else ifneq ($(filter-out clean,$(MAKECMDGOALS)),)
$(error Run make clean separately, then make $(filter-out clean,$(MAKECMDGOALS)))
endif

# Make compares timestamps only, so it cannot see a changed variable or a
# deleted source. Each stamp holds the command line it guards and is rewritten
# only when that line changes: objects rebuild when the compiler, its flags or
# the target ISA change, and the program relinks when the link flags or the
# object list change.
COMPILE_LINE = $(CC) $(CPPFLAGS) $(CFLAGS) $(TARGET_FLAGS)
LINK_LINE = $(COMPILE_LINE) $(LDFLAGS) $(OBJECTS) $(LDLIBS)
stamp = printf '%s\n' '$(subst ','\'',$($(1)))' | cmp -s - $@ || printf '%s\n' '$(subst ','\'',$($(1)))' > $@

build/compile-command: FORCE
	@$(call stamp,COMPILE_LINE)

build/link-command: FORCE
	@$(call stamp,LINK_LINE)

compile_commands.json: FORCE
	python3 $(PRISM_ROOT)/scripts/compile_commands.py $(filter %.c,$(SOURCES)) -- $(COMPILE_LINE)

build/%.c.o: %.c build/compile-command
	$(COMPILE_LINE) -MMD -MP -c $< -o $@

build/%.S.o: %.S build/compile-command
	$(CC) $(CPPFLAGS) $(TARGET_FLAGS) -mno-relax -MMD -MP -c $< -o $@

# -nostdlib also omits libc and libgcc. Linking them after the objects and
# LDLIBS resolves the memcpy and memset calls GCC makes for large copies and
# initializers, and helpers such as 64-bit division; the ISA and ABI flags
# select each library's multilib.
build/program.elf: $(OBJECTS) build/link-command $(GENERATED)/software-target.json
	$(COMPILE_LINE) $(LDFLAGS) $(OBJECTS) \
	  $$(python3 -c 'import json,os; print(" ".join(os.path.relpath(p) for p in json.load(open("$(GENERATED)/software-target.json"))["runtime"]["sources"]))') \
	  $(LDLIBS) -lc -lgcc -o $@

build/program.bin: build/program.elf
	$(OBJCOPY) -O binary --gap-fill=0 $< $@

upload: build/program.elf
	@test -n "$(PORT)" || { echo "Set PORT to the running loader's UART device"; exit 1; }
	python3 $(PRISM_ROOT)/scripts/uart_upload.py --software-target $(GENERATED)/software-target.json \
	  --port "$(PORT)" --image $<

clean:
	rm -rf build
	rm -f compile_commands.json

-include $(OBJECTS:.o=.d)
