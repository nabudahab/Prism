`timescale 1ns/1ps
`include "tile_selection.vh"
`include "riscv_pkg.vh"
`include "datapath_report_pkg.vh"
`include "trap_causes_pkg.vh"
`include "memory_bus_pkg.vh"
`include "memory_map_pkg.vh"
`include "soc_config_pkg.vh"
`include "mmio_if.vh"
`include "memory_port_if.vh"
`include "soc_bench_bindings.vh"
`ifndef PRISM_GATE_LEVEL_SOC
`include "system_tb_performance.svh"
`endif
`ifdef PRISM_FABRIC_COHERENT
`ifdef PRISM_HAS_DCACHE
`include "dcache_uarch_pkg.vh"
`endif
`include "coherence_pkg.vh"
`include "atomic_snoop_uarch_pkg.vh"
`endif

// Independent systems use 100 MHz CPU clocks and asynchronous active-low reset. PROGRAM
// selects RAM-image execution. CASE selects the associated fixture in the adjacent
// system_tb_*.svh files. CASE="peripheral" selects the shared debug-host DUT and
// +case=<name> chooses its scenario.
// Directed boot cases cover address decode, instruction fetch faults, loaded images, FPGA
// reset, ROM restart overlay timing and tile arrays. The application, UART loader and boot-hart
// fixtures check ROM startup. Coherent program fixtures check shared memory across harts.
// Peripheral cases drive ADC, DMA, GPIO, I2C, PWM, QSPI and watchdog transactions.
// Watchdog reset cases check exemption and restart. Base assembly trap cases check trap
// entry and MRET from runner-built images.
// PERFORMANCE_PROFILE records the cycle distribution for each probed hart
// in the program and application cases and checks the totals at completion.
// TILE_HALF_PS puts hart h on its own clock with half-period TILE_HALF_PS[16h +: 16]
// ps (0 keeps it on the 100-MHz clock) in the program, coherent_program,
// watchdog_restart and tile-array fixtures; each samples a hart's retirement
// reports after that hart's falling edge and scales its cycle limit by
// TILE_CYCLE_SCALE.
// Run: make sim configs/base.toml BENCH=system_tb CASE=directed
module system_tb #(
    parameter bit PROGRAM = 0,
    parameter bit CHECK_RETIREMENT = 1,
    parameter int NUM_HARTS = `PRISM_NUM_HARTS,
    parameter string CASE = "",
    parameter logic [31:0] FAULT_PC = memory_map_pkg::UART_BASE,
    parameter string BOOT_ROM_INIT_FILE = "",
    parameter string MEM_INIT_FILE = "",
    parameter string MMIO_INIT_FILE = "",
    parameter bit TEST_PERIPHERALS = 0,
    parameter bit CHECK_FIXTURE = 1,
    parameter int MAX_CPU_CYCLES = 20000,
    parameter int RAM_LAT = 1,
    parameter bit PROFILE_BASE = 0,
    parameter bit PERFORMANCE_PROFILE = 0,
    parameter string RAM_IMAGE = "",
    parameter string ROM_IMAGE = "",
    parameter int CLOCK_HZ = 100000000,
    parameter int PERIPHERAL_HZ = 100000000,
    parameter int BAUD = 115200,
    parameter string RX_TRIGGER = "",
    parameter logic [7:0] RX_BYTE = 0,
    parameter bit APP_LOOPBACK = 0,
    parameter int APP_GPIO_EXPECT = -1,
    parameter int APP_OUTPUT_BITS = 1,
    parameter logic [APP_OUTPUT_BITS-1:0] APP_OUTPUT_MASK = '0,
    parameter logic [APP_OUTPUT_BITS-1:0] APP_OUTPUT_VALUE = '0,
    parameter bit ASYNC_PERIPHERALS = 0,
    parameter bit DMA_UART_LOOPBACK = 0,
    parameter bit DMA_RESET_TEST = 0,
    parameter int DMA_HALF_PS = 0, // half-period of the DMA's own clock; 0 keeps the peripheral clock
    parameter int TRACE_START = 0,
    parameter int TRACE_CYCLES = 0,
    parameter int WD_CPU_HALF = 20,
    parameter string WD_PAYLOAD = "",
    parameter int WD_PAYLOAD_BYTES = 0,
    parameter logic [31:0] WD_PAYLOAD_CRC = 0,
    parameter string FAULT_ROM_INIT_FILE = "",
    parameter logic [63:0] TILE_HALF_PS = '0
);
    // Harts with a nonzero TILE_HALF_PS field run on their own clocks.
    function automatic logic [NUM_HARTS-1:0] async_tiles();
        logic [NUM_HARTS-1:0] selected;
        for (int hart = 0; hart < NUM_HARTS; hart++) begin
            selected[hart] = hart < 4 && TILE_HALF_PS[16*hart +: 16] != 0;
        end
        return selected;
    endfunction

    // Ratio of the slowest to the fastest clock among clk (5000 ps half-period)
    // and the tile clocks, rounded up: cycle limits counted on any of them
    // scale by it.
    function automatic int cycle_scale();
        int slowest;
        int fastest;
        slowest = 5000;
        fastest = 5000;
        for (int hart = 0; hart < NUM_HARTS && hart < 4; hart++) begin
            if (TILE_HALF_PS[16*hart +: 16] != 0) begin
                slowest = slowest > int'(TILE_HALF_PS[16*hart +: 16]) ? slowest : int'(TILE_HALF_PS[16*hart +: 16]);
                fastest = fastest < int'(TILE_HALF_PS[16*hart +: 16]) ? fastest : int'(TILE_HALF_PS[16*hart +: 16]);
            end
        end
        return (slowest + fastest - 1) / fastest;
    endfunction

    localparam logic [NUM_HARTS-1:0] ASYNC_TILES = async_tiles();
    localparam int TILE_CYCLE_SCALE = cycle_scale();

    initial begin
        assert (NUM_HARTS <= 4 || TILE_HALF_PS == '0)
        else begin
            $fatal(1, "TILE_HALF_PS describes at most four harts");
        end
    end

    function automatic memory_bus_pkg::byte_mask_t test_word_lanes(input logic [31:0] address);
        return address[2] ? 8'hf0 : 8'h0f;
    endfunction

    function automatic logic [31:0] test_read_word(
        input logic [31:0] address,
        input memory_bus_pkg::beat_t data
    );
        return address[2] ? data[63:32] : data[31:0];
    endfunction

`ifdef PRISM_GATE_LEVEL_SOC
    if (PROGRAM || CASE == "program") begin : program_mode
        `include "system_tb_program.svh"
    end
    else begin : unsupported_gate_level_case
        initial begin
            $fatal(1, "The SoC netlist view requires the RAM program case");
        end
    end
`elsif PRISM_EXTERNAL_MEMORY
    if (CASE == "application" || CASE == "uart_loader" || CASE == "boot_hart") begin : app
        `include "system_tb_application.svh"
    end
    else begin : unsupported_storage_fixture
        initial begin
            $fatal(1, "Select a case that drives the external memory port");
        end
    end
`else
`ifdef PRISM_TILE_ARRAY
`ifdef PRISM_FABRIC_COHERENT
    localparam bit COHERENT_ARRAY = 1;
`else
    localparam bit COHERENT_ARRAY = 0;
`endif
`else
    localparam bit COHERENT_ARRAY = 0;
`endif
    if (CASE == "coherent_program") begin : coherent_program
`include "system_tb_coherent_program.svh"
    end
    else if (CASE == "peripheral" || CASE == "peripheral_adc" || CASE == "peripheral_dma" ||
        CASE == "peripheral_gpio_single" || CASE == "peripheral_gpio" || CASE == "peripheral_i2c" ||
        CASE == "peripheral_pwm" || CASE == "peripheral_spi" || CASE == "peripheral_watchdog") begin : peripheral
        `include "system_tb_peripheral_host.svh"
        `include "system_tb_peripheral_adc.svh"
        `include "system_tb_peripheral_dma.svh"
        `include "system_tb_peripheral_gpio_single.svh"
        `include "system_tb_peripheral_gpio.svh"
        `include "system_tb_peripheral_i2c.svh"
        `include "system_tb_peripheral_pwm.svh"
        `include "system_tb_peripheral_spi.svh"
        `include "system_tb_peripheral_watchdog.svh"
    end
    else if (CASE == "watchdog_exempt") begin : watchdog_exempt
        `include "system_tb_watchdog_exempt.svh"
    end
    else if (CASE == "watchdog_restart") begin : watchdog_restart
        `include "system_tb_watchdog_restart.svh"
    end
    else if (CASE == "assembly_trap") begin : assembly_trap
        `include "system_tb_assembly_trap.svh"
    end
    else if (CASE == "application" || CASE == "uart_loader" || CASE == "boot_hart") begin : app
        `include "system_tb_application.svh"
    end
    else if (PROGRAM || CASE == "program") begin : program_mode
        `include "system_tb_program.svh"
    end
    else begin : directed
        wire [7:0] done;
        if (CASE == "" || CASE == "address") begin : bus_address
            `include "system_tb_address.svh"
        end
        else begin : address_inactive
            assign done[0] = 1;
        end

        // Trial 0 uses FAULT_PC; trial 1 fetches the first address past RAM.
        // The suite selects this case for a core that declares
        // validated_instruction_fault_isolation.
        for (genvar trial = 0; trial < 2; trial++) begin : fault_trials
            if (CASE == "instruction_access_fault") begin : instruction_access_fault
                `include "system_tb_instruction_access_fault.svh"
            end
            else begin : inactive
                assign done[1 + trial] = 1;
            end
        end

        if (CASE == "boot") begin : boot
            `include "system_tb_boot.svh"
        end
        else begin : boot_inactive
            assign done[3] = 1;
        end

        if (CASE == "fpga") begin : fpga
            `include "system_tb_fpga.svh"
        end
        else begin : fpga_inactive
            assign done[4] = 1;
        end

        if (CASE == "" || CASE == "restart_overlay") begin : restart_overlay
            `include "system_tb_restart_overlay.svh"
        end
        else begin : restart_overlay_inactive
            assign done[5] = 1;
        end

        if (COHERENT_ARRAY && CASE == "") begin : tile_array
            `include "system_tb_tile_array.svh"
        end
        else begin : tile_array_inactive
            assign done[7] = 1'b1;
        end

        assign done[6] = 1;

        initial begin
            assert (CASE == "" || CASE == "address" || CASE == "instruction_access_fault" ||
                CASE == "boot" || CASE == "fpga" || CASE == "assembly_trap" ||
                CASE == "restart_overlay")
                else begin
                    $fatal(1, "FAIL: unknown system CASE %s", CASE);
                end
            wait (&done);
            $display("PASS: system_tb CASE=%s", CASE == "" ? "directed" : CASE);
            $finish;
        end
    end
`endif
endmodule
