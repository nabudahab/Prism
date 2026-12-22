"""Exercise the ROM dispatch body with host CSR, MMIO and callback models.

The models check routing, acknowledgment and disabled causes; RTL program
checks establish interrupt timing and synchronized-level deassertion.
"""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest

from scripts.build.layout import Layout
from scripts.firmware import build
from tests.soc_inputs import fixture_path, soc_text

ROOT = Path(__file__).resolve().parents[1]


class RomInterruptTests(unittest.TestCase):
    """Check the boot service's interrupt setup and handoff under different SoC bindings."""

    @unittest.skipUnless(shutil.which('cc'), 'Host C compiler unavailable')
    def test_rom_dispatch_acknowledgment_and_direct_paths(self):
        source = (ROOT / 'boot/trap.c').read_text()
        anchor = r'#define CALL_IRQ\(slot\)[\s\S]*?(?=\n\nvolatile fault_info_t last_fault;)'
        self.assertEqual(len(re.findall(anchor, source)), 1)
        source = re.sub(anchor, 'void record_callback(const char *name);\n'
                        '#define CALL_IRQ(slot) record_callback(#slot)', source)
        with tempfile.TemporaryDirectory(prefix='prism-rom-interrupt-') as directory:
            output = Path(directory)
            (output / 'trap.c').write_text(source)
            (output / 'trap.h').write_text('''#include <stdint.h>
#include "trap_causes.h"
typedef struct { uint32_t mcause, mepc, mtval, mhartid; } fault_info_t;
void trap_handler(uint32_t, uint32_t, uint32_t, uint32_t);
''')
            (output / 'riscv.h').write_text('''extern uint32_t fake_mie;
#define csr_read(csr) fake_mie
#define csr_write(csr, value) ((void)(value))
#define csr_read_clear(csr, mask) (0u)
void record_fence(void);
#define fence() record_fence()
#define MWBERR_VALID 1u
#define MWBERR_OVERFLOW 2u
''')
            (output / 'prism_memory_map.h').write_text('''#include <stdint.h>
#if PRISM_HAS_IRQ_CONTROLLER
struct irq_model { uint32_t msip, msip_clear, current_irq; };
volatile struct irq_model *irq_registers(void);
typedef volatile struct irq_model prism_irq_regs_t;
#define PRISM_BOOT_IRQ_BASE irq_registers()
#endif
''')
            (output / 'image.h').write_bytes((ROOT / 'boot/image.h').read_bytes())
            (output / 'trap_causes.h').write_bytes((ROOT / 'firmware/include/trap_causes.h').read_bytes())
            (output / 'main.c').write_text('''#include <stdint.h>
#include <string.h>
#include "trap.h"
#include "prism_memory_map.h"
#include "image.h"
const app_image_t __app_start = {.magic = VALID_IMAGE ? APP_MAGIC : 0};
uint32_t fake_mie = UINT32_C(1) << IRQ_SOFTWARE;
int callbacks;
unsigned dispatch_calls;
uint32_t dispatched_id;
unsigned fences;
unsigned accesses;
#if PRISM_HAS_IRQ_CONTROLLER
static volatile struct irq_model irq_model;

volatile struct irq_model *irq_registers(void)
{
    ++accesses;
    return &irq_model;
}
#endif

void record_fence(void)
{
    ++fences;
#if PRISM_HAS_IRQ_CONTROLLER
    if (fake_mie == (UINT32_C(1) << IRQ_EXTERNAL) && irq_model.current_irq != 0) {
        fences += 100;
    }
#endif
}

static void record_dispatch(uint32_t claim_id)
{
    ++dispatch_calls;
    dispatched_id = claim_id;
#if PRISM_HAS_IRQ_CONTROLLER
    // Model CURRENT_IRQ reads reflecting controller state after the claim.
    irq_model.current_irq = 0;
#endif
}

void (*const __external_irq_dispatch_ptr)(uint32_t) = record_dispatch;

void record_callback(const char *name) {
    callbacks += strcmp(name, "__software_irq_handler_ptr") == 0 ? 1 : 100;
}
int main(void) {
    for (int retained = 0; retained < 2; retained++) {
#if PRISM_HAS_IRQ_CONTROLLER
        irq_model.msip = (uint32_t)retained;
        irq_model.msip_clear = 0;
#endif
        trap_handler(INTERRUPT_BIT | IRQ_SOFTWARE, 0, 0, 0);
        if (callbacks != (retained + 1) * VALID_IMAGE) {
            return 1;
        }
#if PRISM_HAS_IRQ_CONTROLLER
        if (irq_model.msip_clear != 1) {
            return 2;
        }
#endif
    }
    fake_mie = 0;
#if PRISM_HAS_IRQ_CONTROLLER
    irq_model.msip_clear = 0;
#endif
    trap_handler(INTERRUPT_BIT | IRQ_SOFTWARE, 0, 0, 0);
    if (callbacks != 2 * VALID_IMAGE) {
        return 3;
    }
#if PRISM_HAS_IRQ_CONTROLLER
    if (irq_model.msip_clear != 0) {
        return 4;
    }
#endif
    fake_mie = UINT32_C(1) << IRQ_EXTERNAL;
    fences = 0;
    accesses = 0;
    trap_handler(INTERRUPT_BIT | IRQ_EXTERNAL, 0, 0, 0);
#if PRISM_HAS_IRQ_CONTROLLER
    if (dispatch_calls != 0 || accesses != 1 || fences != 0 || irq_model.current_irq != 0) {
        return 5;
    }
    // Source bit 31 has claim ID 32.
    irq_model.current_irq = 32;
    trap_handler(INTERRUPT_BIT | IRQ_EXTERNAL, 0, 0, 0);
    if (dispatch_calls != 1 || dispatched_id != 32 || accesses != 3 ||
        fences != 1 || irq_model.current_irq != 32) {
        return 6;
    }
#else
    if (dispatch_calls != 1 || dispatched_id != 0 || accesses != 0 || fences != 0) {
        return 7;
    }
#endif
    return 0;
}
''')
            for controller in (0, 1):
                for valid in (0, 1):
                    with self.subTest(controller=controller, valid_image=valid):
                        executable = output / f'probe-{controller}-{valid}'
                        compiled = subprocess.run(['cc', '-std=c11', f'-DPRISM_HAS_IRQ_CONTROLLER={controller}',
                            f'-DVALID_IMAGE={valid}', str(output / 'trap.c'), str(output / 'main.c'),
                            '-o', str(executable)], capture_output=True, text=True, timeout=30)
                        self.assertEqual(compiled.returncode, 0, compiled.stderr)
                        result = subprocess.run([str(executable)], capture_output=True, text=True, timeout=10)
                        self.assertEqual(result.returncode, 0, f'ROM probe check {result.returncode}: {result.stderr}')

    @unittest.skipUnless(shutil.which(os.environ.get('CROSS_COMPILE', 'riscv-none-elf-') + 'gcc'),
                         'RISC-V GCC unavailable')
    def test_loader_controller_access_matches_installed_hardware(self):
        text = soc_text(fixture_path('scalar'))
        pattern = r'\[peripherals\.irq\]\n[\s\S]*?(?=\n\[|\Z)'
        self.assertEqual(len(re.findall(pattern, text)), 1)
        without_controller = re.sub(pattern, '', text)
        without_controller, disabled = re.subn(
            r'(?m)^\[peripherals\.(?:uart|spi|gpio_a)\]$', r'\g<0>\ninterrupt = false', without_controller)
        self.assertEqual(disabled, 3)
        with tempfile.TemporaryDirectory(prefix='prism-rom-controller-') as directory:
            output = Path(directory)
            moved = text.replace('[peripherals.irq]\n', '[peripherals.irq]\nregion = "sysctrl"\n')
            for name, contents in (('absent', without_controller), ('default', text), ('moved', moved)):
                with self.subTest(controller=name):
                    config = output / f'soc-{name}.toml'
                    config.write_text(contents)
                    selected = Layout(config, build_root=output / f'layout-{name}')
                    result = build('loader', output / f'loader-{name}', clock_hz=100000000,
                                   peripheral_hz=100000000, selected_layout=selected)
                    installed = [f"-DPRISM_BOOT_IRQ_BASE=0x{device['base']:08x}" for device in selected.peripherals
                                 if 'interrupt_controller' in device['data']]
                    self.assertEqual(len(installed), int(name != 'absent'))
                    self.assertEqual([flag for flag in result['command'] if 'PRISM_BOOT_IRQ_BASE' in flag], installed)
                    self.assertGreater(result['bytes'], 0)
                    self.assertEqual(json.loads((output / f'loader-{name}/build.json').read_text())['bytes'],
                                     result['bytes'])


if __name__ == '__main__':
    unittest.main()
