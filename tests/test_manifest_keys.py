"""Reject misspelled keys in framework-defined manifest records before generation.

Run: PYTHONPATH=. python3 -m unittest tests.test_manifest_keys
"""
from pathlib import Path
import tempfile
import tomllib
import unittest

from tests.soc_inputs import supplied_configs
from scripts.build import manifests

ROOT = Path(__file__).resolve().parents[1]


class ManifestKeyTests(unittest.TestCase):
    """Verify that each framework schema accepts its own keys and diagnoses typos."""

    def reject(self, text, schema, key):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'input.toml'
            path.write_text(text)
            with self.assertRaises(ValueError) as raised:
                manifests.load(path, schema)
            message = str(raised.exception)
            self.assertIn(str(path), message)
            self.assertIn(key, message)
            self.assertIn('allowed keys:', message)

    def test_unknown_root_keys_in_every_kind(self):
        for name in ('SOC', 'SYSTEM', 'TILE', 'COMPONENT', 'MEMORY', 'CHECKS', 'RUNTIME', 'SERVICE', 'BENCH', 'TRAPS'):
            with self.subTest(kind=name):
                self.reject('misspelled = 1', getattr(manifests, name), 'misspelled')

    def test_unknown_nested_keys(self):
        for schema, text, key in (
            (manifests.SOC, '[peripherals.sensor]\nconnetions = {}', 'peripherals.sensor.connetions'),
            (manifests.COMPONENT, '[entrypoints.core]\nfliles = []', 'entrypoints.core.fliles'),
            (manifests.COMPONENT, '[entrypoints.data_cache.integration]\ndefnes = []', 'entrypoints.data_cache.integration.defnes'),
            (manifests.COMPONENT, '[bus_master]\ninteface = "x"', 'bus_master.inteface'),
            (manifests.COMPONENT, '[proof]\ncycels = 12', 'proof.cycels'),
            (manifests.COMPONENT, '[dma_controller]\nrequest_port = "requests"', 'dma_controller.request_port'),
            (manifests.COMPONENT, '[dma_requests.tx]\nprot = "tx_request"', 'dma_requests.tx.prot'),
            (manifests.COMPONENT, '[integration]\nmasters_count_parameter = "NUM_MASTERS"', 'integration.masters_count_parameter'),
            (manifests.COMPONENT, '[ports.signal]\nwidht = 8', 'ports.signal.widht'),
            (manifests.COMPONENT, '[component_slots.custom]\ninteface = "test"', 'component_slots.custom.inteface'),
            (manifests.COMPONENT, '[resources.pad]\ndirecions = []', 'resources.pad.direcions'),
            (manifests.COMPONENT, '[system_clock]\ninput_hzz = 1', 'system_clock.input_hzz'),
            (manifests.COMPONENT, '[[registers]]\nacess = "rw"', 'registers[0].acess'),
            (manifests.COMPONENT, '[[registers]]\n[registers.fields.enable]\nwidht = 1', 'registers[0].fields.enable.widht'),
            (manifests.COMPONENT, '[[bench_roles]]\npn = {}', 'bench_roles[0].pn'),
            (manifests.MEMORY, '[mmio.regions.sensor]\nbyets = 4096', 'mmio.regions.sensor.byets'),
            (manifests.SYSTEM, '[board.pins.ja]\nouptut = "mcu.gpio_out"', 'board.pins.ja.ouptut'),
            (manifests.SYSTEM, '[socs.mcu]\nmanfest = "soc.toml"', 'socs.mcu.manfest'),
            (manifests.COMPONENT, '[[test_runners]]\nscirpt = "x.py"', 'test_runners[0].scirpt'),
        ):
            with self.subTest(key=key):
                self.reject(text, schema, key)

    def test_bench_roles_require_unique_lowercase_names_and_pin_tables(self):
        for text, field in (
            ('name = "Upper"\npins = {}', 'name'),
            ('pins = {}', 'name'),
            ('name = "sensor"', 'pins'),
            ('name = "sensor"\npins = []', 'pins'),
            ('name = "sensor"\npins = { signal = 1 }', 'pins'),
            ('name = "sensor"\npins = {}\n[[bench_roles]]\nname = "sensor"\npins = {}', 'name'),
        ):
            with self.subTest(text=text), self.assertRaisesRegex(ValueError, rf'bench_roles\[\d+\]\.{field}'):
                manifests.validate(tomllib.loads('[[bench_roles]]\n' + text), manifests.COMPONENT, 'input.toml')

    def test_dma_contract_keys_are_accepted(self):
        records = (
            (manifests.COMPONENT, '''[bus_master]
interface = "prism_mmio64_v1"
port = "memory"
[dma_controller]
interface = "prism_dma_request_v1"
requests_port = "requests"
present_parameter = "REQUEST_PRESENT"
[dma_requests.tx]
interface = "prism_dma_request_v1"
port = "tx_request"
[integration]
master_count_parameter = "NUM_MASTERS"
'''),
            (manifests.SOC, '[peripherals.uart]\ndma_requests = { tx = "uart_tx", rx = "uart_rx" }\n'),
            (manifests.MEMORY, '[dma_requests]\nuart_tx = 1\nuart_rx = 2\n'),
        )
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'dma.toml'
            for schema, text in records:
                with self.subTest(text=text):
                    path.write_text(text)
                    self.assertTrue(manifests.load(path, schema))

    def test_shipped_manifests_have_known_keys(self):
        maps = set()
        for config in supplied_configs():
            if 'socs' not in manifests.read(config):
                soc, _ = manifests.load_inherited(config, manifests.SOC, manifests.SOC_PATHS, ('peripherals',))
                maps.update(manifests.memory_map(soc['memory'])[1])
        for path in (ROOT / 'source').rglob('*.toml'):
            schema = manifests.COMPONENT
            if path.name == 'trap_causes.toml':
                schema = manifests.TRAPS
            elif path.name == 'tile.toml':
                schema = manifests.TILE
            elif path in maps:
                schema = manifests.MEMORY
            elif path.name.endswith('_tb.toml'):
                # Bench descriptions carry their bench's name, including one
                # beside a gate-level bench in checks/.
                schema = manifests.BENCH
            elif 'checks' in path.parts:
                schema = manifests.CHECKS
            elif 'source' in manifests.read(path):
                schema = manifests.BENCH
            with self.subTest(path=path):
                manifests.load(path, schema)


if __name__ == '__main__':
    unittest.main()
