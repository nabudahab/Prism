"""Create fixed-width components for native-port and isolation tests.

Writes a width_fixture core component and a test SoC that installs it under
the supplied root. The
synthetic core registers an ISSUE_LANES-wide request vector, which lets tests
check native port widths and package isolation. layout() loads the test SoC."""
import shutil
from pathlib import Path
from unittest.mock import patch

from scripts.build import layout
from tests.soc_inputs import fixture_input, soc_text

ROOT = Path(__file__).resolve().parents[1]


class ComponentFixture:
    """Supply one synthetic core with independent issue and write-port widths."""
    def __init__(self, root, lanes=4, ports=4):
        self.root = Path(root)
        (self.root / 'configs').mkdir(parents=True)
        (self.root / 'source/core_tiles').mkdir(parents=True)
        for name in ('contracts', 'soc', 'platform', 'memory_primitives', 'memory_fabrics', 'caches'):
            if name == "soc":
                shutil.copytree(fixture_input('scalar', 'assembly').parent, self.root / fixture_input('scalar', 'assembly').parent.relative_to(ROOT))
            else:
                (self.root / "source" / name).symlink_to(ROOT / "source" / name, target_is_directory=True)
        for name in ('scripts', 'verification', 'testbench', 'boot'):
            (self.root / name).symlink_to(ROOT / name, target_is_directory=True)
        (self.root / 'Makefile').symlink_to(ROOT / 'Makefile')
        self.component = self.root / 'source/core_tiles/width_fixture'
        self.component.mkdir()
        (self.component / 'core_uarch_pkg.vh').write_text(f'''`ifndef FIXTURE_UARCH_PKG_VH
`define FIXTURE_UARCH_PKG_VH
package core_uarch_pkg;
    parameter int ISSUE_LANES = {lanes};
    parameter int WRITE_PORTS = {ports};
    localparam string ISA_MARCH = "rv32i_zicsr_zifencei";
    localparam logic [25:0] ISA_EXTENSIONS = 26'h100;
    localparam string ISA_CUSTOM_EXTENSIONS = "";
endpackage
`endif
''')
        (self.component / 'fixture_core.sv').write_text('''`include "core_uarch_pkg.vh"
// One-cycle registered vector response; asynchronous active-low reset clears it.
module fixture_core (
    input logic clk, n_rst,
    input logic [core_uarch_pkg::ISSUE_LANES-1:0] request_valid,
    output logic [core_uarch_pkg::ISSUE_LANES-1:0] response_ready
);
    always_ff @(posedge clk or negedge n_rst) begin
        if (!n_rst) begin
            response_ready <= '0;
        end
        else begin
            response_ready <= request_valid;
        end
    end
endmodule
''')
        (self.component / 'fixture_tile.sv').write_text('''`include "cache_fabric_if.vh"
`include "datapath_report_if.vh"
// Infrastructure-only tile; each private package supplies this component’s fixed width.
module fixture_tile #(parameter int CORE_ID = 0) (
    input logic clk, n_rst,
    cache_fabric_if cache_bus, datapath_report_if.producer report,
    input logic soft_irq, timer_irq, external_irq,
    output logic halted, flushed
);
    logic [core_uarch_pkg::ISSUE_LANES-1:0] ready;
    fixture_core core(clk, n_rst, {core_uarch_pkg::ISSUE_LANES{!cache_bus.instruction_wait}}, ready);
    assign halted = &ready;
    assign flushed = halted;
    assign report.retired = '0;
    assign cache_bus.instruction_read = 0;
    assign cache_bus.instruction_address = 0;
    assign cache_bus.data_read = 0;
    assign cache_bus.data_write = 0;
    assign cache_bus.data_address = 0;
    assign cache_bus.data_write_data = 0;
    assign cache_bus.data_mask = 0;
endmodule
''')
        (self.component / 'checks.toml').write_text('cache_boundary = false\n')
        (self.component / 'core.toml').write_text('''name = "width_fixture"
retirement_stream = false
uarch = "core_uarch_pkg.vh"
dependencies = ["../../contracts/component.toml"]
verification = "checks.toml"
include_dirs = ["."]
files = ["core_uarch_pkg.vh", "fixture_core.sv", "fixture_tile.sv"]

[interfaces]
cache = "prism_cache_fabric_v1"
report = "prism_retirement_v1"

[entrypoints.tile]
top = "fixture_tile"
files = ["fixture_core.sv", "fixture_tile.sv"]

[entrypoints.core]
top = "fixture_core"
files = ["fixture_core.sv"]

[entrypoints.core_synthesis]
top = "fixture_core"
files = ["fixture_core.sv"]

# Test-only metadata satisfies the exporter schema; this fixture executes no ISA.
[capabilities]
status = "partial"
xlen = 32
privilege_modes = ["m"]
compiler_abi = "ilp32"
interrupt_inputs = []
instruction_access_faults = false
data_access_faults = false
mmio = "unsupported"
evidence = ["fixture_core.sv"]
limitations = ["Synthetic infrastructure fixture, not an executable processor."]

''')
        (self.component / 'tile.toml').write_text('name = "width_fixture"\ncore = "core.toml"\ninstruction_cache = false\ndata_cache = false\n')
        # Compose the generated tile with the shared assembly manifest inputs.
        context = ROOT / 'testbench/soc/component_test.toml'
        config = soc_text(context).replace(str(ROOT) + '/', '../')

        assert config.count('name = "component_test"') == 1
        config = config.replace('name = "component_test"', 'name = "fixture"')
        config = 'tile = "../source/core_tiles/width_fixture/tile.toml"\n' + config
        (self.root / 'configs/fixture.toml').write_text(config)

    def layout(self, **kwargs):
        with patch.object(layout, 'ROOT', self.root):
            return layout.Layout('fixture', **kwargs)
