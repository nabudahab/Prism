`include "tile_selection.vh"
`include "riscv_pkg.vh"
`include "memory_bus_pkg.vh"
`include "memory_map_pkg.vh"
`include "soc_config_pkg.vh"
`include "memory_port_if.vh"
`include "mmio_if.vh"
`include "cache_fabric_if.vh"
`include "coherent_bus_if.vh"
`include "datapath_report_if.vh"

// SoC around the cpu tile/fabric assembly, private RAM/ROM and a generated
// peripheral bank. clk clocks cpu and memory; ASYNC_PERIPHERALS selects
// peripheral_clk for devices. cpu receives separate tile/fabric resets, per-hart
// software IRQs and the peripheral master ports after their clock crossings.
// Board/bridge resets assert together across the MMIO crossing. The board-domain
// sequencer snapshots watchdog EXEMPT, resets selected blocks and releases the tile
// after every target releases. SEPARATE_BOARD_RESET preserves watchdog control
// state across bridge resets. RAM contents survive each reset. With on-chip RAM,
// the physical RAM debug port follows the host timing in ram.sv. With external
// RAM (PRISM_EXTERNAL_MEMORY), the generated mem_* ports carry RAM beats, the
// debug port reads zero and ignores writes, and MEM_INIT_FILE and RAM_LAT are unused.
// test_port is the router's test requester. Tie its valid low when unused.
// halted reports final stop and cleanup across all harts.
module system #(
    parameter int NUM_HARTS = `PRISM_NUM_HARTS,
    parameter logic [31:0] RESET_PC = memory_map_pkg::BOOT_ROM_BASE,
    parameter string MEM_INIT_FILE = "meminit.mem",
    parameter string BOOT_ROM_INIT_FILE = "",
    parameter bit ENABLE_MMIO = 0,
    parameter bit ENABLE_SERIAL = 1,

    // With zero, peripherals use clk/n_rst directly. With one, supply both
    // peripheral clock/reset inputs, including when their clocks equal clk.
    parameter bit ASYNC_PERIPHERALS = 0,
    parameter int RAM_LAT = 1,

    // Bridge restart opt-in; installed reset sources always enable the ROM overlay.
    parameter bit ENABLE_APP_RESTART = 0,
    parameter bit SEPARATE_BOARD_RESET = 0
)(
    input logic clk,
    input logic n_rst,
    input tri0 peripheral_clk,
    input tri0 peripheral_n_rst,
    input tri0 board_n_rst,
    memory_port_if.target test_port,
    output logic halted,
    input logic [soc_config_pkg::RAM_DEBUG_ADDR_W-1:0] dbg_addr,
    input logic dbg_write,
    input logic [31:0] dbg_data_in,
    output logic [31:0] dbg_data_out,
    mmio_if.host mmio,
`include "memory_ports.vh"
`include "soc_ports.vh"
    input tri0 soft_irq,
    input tri0 timer_irq,
    input tri0 external_irq,

    // Hold stable through the sequencer's CPU hold so restart selection settles
    // before the tile releases. A watchdog request also selects restart.
    input tri0 RESTART_APPLICATION
);
    import riscv_pkg::*;
    import memory_bus_pkg::*;
    logic peripheral_timer_irq;
    logic peripheral_external_irq;
    logic [NUM_HARTS-1:0] peripheral_software_irq;
    logic [NUM_HARTS-1:0] core_software_irq;
    logic core_timer_irq;
    logic core_external_irq;

    logic soc_reset_request;
    logic reset_acknowledge;
    logic reset_active;
    logic cpu_hold;
    logic cpu_n_rst;
    logic fabric_n_rst;
    logic bus_n_rst;
    logic ram_n_rst;
    logic rom_n_rst;
    logic device_n_rst;
    localparam int PERIPHERAL_PORTS = `PRISM_PERIPHERAL_PORTS;
    localparam int EXEMPT_WORDS = `PRISM_EXEMPT_WORDS;
    logic [EXEMPT_WORDS-1:0][31:0] watchdog_exempt;
    logic [EXEMPT_WORDS-1:0][31:0] exempt_snapshot;
    logic [PERIPHERAL_PORTS+4:0] reset_observed;
    logic [PERIPHERAL_PORTS+4:0] reset_released;
    logic cpu_observed;
    logic cpu_released;
    wire device_clk = ASYNC_PERIPHERALS ? peripheral_clk : clk;
    wire peripheral_input_n_rst = ASYNC_PERIPHERALS ? peripheral_n_rst : n_rst;
    wire cause_n_rst = SEPARATE_BOARD_RESET ? board_n_rst : peripheral_input_n_rst;
    wire sequence_n_rst = cause_n_rst && n_rst && peripheral_input_n_rst;

    soc_reset_controller #(.BLOCKS(PERIPHERAL_PORTS + 5), .EXEMPT_WORDS(EXEMPT_WORDS)) soc_reset (
        .clk(device_clk), .board_n_rst(sequence_n_rst), .request(soc_reset_request),
        .exempt(watchdog_exempt), .observed(reset_observed), .released(reset_released),
        .cpu_observed(cpu_observed), .cpu_released(cpu_released),
        .exempt_snapshot(exempt_snapshot), .reset_active(reset_active), .cpu_hold(cpu_hold),
        .acknowledge(reset_acknowledge)
    );

    soc_reset_leaf tile_reset (
        .clk(clk), .source_n_rst(n_rst), .board_n_rst(cause_n_rst), .hold_reset(cpu_hold),
        .n_rst(cpu_n_rst), .observed(cpu_observed), .released(cpu_released)
    );
    soc_reset_leaf fabric_reset (
        .clk(clk), .source_n_rst(n_rst), .board_n_rst(cause_n_rst), .hold_reset(reset_active),
        .n_rst(fabric_n_rst), .observed(reset_observed[PERIPHERAL_PORTS]),
        .released(reset_released[PERIPHERAL_PORTS])
    );
    soc_reset_leaf bus_reset (
        .clk(clk), .source_n_rst(n_rst), .board_n_rst(cause_n_rst), .hold_reset(reset_active),
        .n_rst(bus_n_rst), .observed(reset_observed[PERIPHERAL_PORTS+1]),
        .released(reset_released[PERIPHERAL_PORTS+1])
    );
    soc_reset_leaf ram_reset (
        .clk(clk), .source_n_rst(n_rst), .board_n_rst(cause_n_rst), .hold_reset(reset_active),
        .n_rst(ram_n_rst), .observed(reset_observed[PERIPHERAL_PORTS+2]),
        .released(reset_released[PERIPHERAL_PORTS+2])
    );
    soc_reset_leaf rom_reset (
        .clk(clk), .source_n_rst(n_rst), .board_n_rst(cause_n_rst), .hold_reset(reset_active),
        .n_rst(rom_n_rst), .observed(reset_observed[PERIPHERAL_PORTS+3]),
        .released(reset_released[PERIPHERAL_PORTS+3])
    );
    soc_reset_leaf transport_reset (
        .clk(device_clk), .source_n_rst(peripheral_input_n_rst), .board_n_rst(cause_n_rst),
        .hold_reset(reset_active), .n_rst(device_n_rst),
        .observed(reset_observed[PERIPHERAL_PORTS+4]), .released(reset_released[PERIPHERAL_PORTS+4])
    );

    // The generated bank supplies retained timer/external levels. Two CPU
    // flops synchronize each level; direct soft_irq/timer_irq/external_irq inputs
    // must already be synchronous to clk. MMIO transport carries no IRQ state.
    if (ASYNC_PERIPHERALS) begin : interrupt_crossing
        (* ASYNC_REG = "TRUE" *) logic [1:0] timer_sync;
        (* ASYNC_REG = "TRUE" *) logic [1:0] external_sync;
        (* ASYNC_REG = "TRUE" *) logic [NUM_HARTS-1:0] software_meta;
        (* ASYNC_REG = "TRUE" *) logic [NUM_HARTS-1:0] software_sync;

        always_ff @(posedge clk or negedge cpu_n_rst) begin
            if (!cpu_n_rst) begin
                timer_sync <= 0;
                external_sync <= 0;
                software_meta <= '0;
                software_sync <= '0;
            end
            else begin
                timer_sync <= {timer_sync[0], peripheral_timer_irq};
                external_sync <= {external_sync[0], peripheral_external_irq};
                software_meta <= peripheral_software_irq;
                software_sync <= software_meta;
            end
        end

        assign core_timer_irq = timer_irq | timer_sync[1];
        assign core_external_irq = external_irq | external_sync[1];
        assign core_software_irq = {NUM_HARTS{soft_irq}} | software_sync;
    end
    else begin : same_clock_interrupts
        assign core_timer_irq = timer_irq | peripheral_timer_irq;
        assign core_external_irq = external_irq | peripheral_external_irq;
        assign core_software_irq = {NUM_HARTS{soft_irq}} | peripheral_software_irq;
    end

    memory_port_if ramif(), physical_ramif(), romif(), rom_storageif();
    mmio_if cpu_mmio(), peripherals();
    if (ASYNC_PERIPHERALS) begin : peripheral_crossing
        mmio_cdc bridge (.cpu(cpu_mmio), .peripheral_clk(peripheral_clk),
            .peripheral_n_rst(device_n_rst), .peripheral(peripherals));
    end
    else begin : same_clock_peripherals
        assign peripherals.clk = cpu_mmio.clk;
        assign peripherals.n_rst = device_n_rst;
        assign peripherals.valid = cpu_mmio.valid;
        assign peripherals.write = cpu_mmio.write;
        assign peripherals.address = cpu_mmio.address;
        assign peripherals.write_data = cpu_mmio.write_data;
        assign peripherals.byte_enable = cpu_mmio.byte_enable;
        assign cpu_mmio.ready = peripherals.ready;
        assign cpu_mmio.error = peripherals.error;
        assign cpu_mmio.read_data = peripherals.read_data;
    end

    // Bus masters in the peripheral bank, such as a DMA, are mmio_if.vh hosts
    // in the bank's clock domain; the fabric is their device in clk. With no
    // master the one array element stays idle.
    localparam int NUM_MASTERS = `PRISM_NUM_MASTERS;
    localparam int MASTER_PORTS = NUM_MASTERS > 0 ? NUM_MASTERS : 1;
    mmio_if master_requests[MASTER_PORTS](); // at the peripheral bank
    mmio_if masters[MASTER_PORTS](); // at the fabric
    for (genvar master = 0; master < MASTER_PORTS; master++) begin : master_ports
        if (master >= NUM_MASTERS) begin : unused
            assign masters[master].clk = clk;
            assign masters[master].n_rst = fabric_n_rst;
            assign masters[master].valid = 1'b0;
            assign masters[master].write = 1'b0;
            assign masters[master].address = '0;
            assign masters[master].write_data = '0;
            assign masters[master].byte_enable = '0;
            assign master_requests[master].ready = 1'b0;
            assign master_requests[master].error = 1'b0;
            assign master_requests[master].read_data = '0;
        end
        else if (ASYNC_PERIPHERALS) begin : crossing
            // mmio_cdc names its sides for the MMIO direction. Here the
            // master in peripheral_clk is the bridge's cpu side and the
            // fabric in clk is its peripheral side.
            mmio_cdc bridge (.cpu(master_requests[master]), .peripheral_clk(clk),
                .peripheral_n_rst(fabric_n_rst), .peripheral(masters[master]));
        end
        else begin : same_clock
            assign masters[master].clk = master_requests[master].clk;
            assign masters[master].n_rst = master_requests[master].n_rst;
            assign masters[master].valid = master_requests[master].valid;
            assign masters[master].write = master_requests[master].write;
            assign masters[master].address = master_requests[master].address;
            assign masters[master].write_data = master_requests[master].write_data;
            assign masters[master].byte_enable = master_requests[master].byte_enable;
            assign master_requests[master].ready = masters[master].ready;
            assign master_requests[master].error = masters[master].error;
            assign master_requests[master].read_data = masters[master].read_data;
        end
    end

    soc_peripherals #(.NUM_HARTS(NUM_HARTS), .ENABLE_SERIAL(ENABLE_SERIAL), .ENABLE_EXTERNAL(ENABLE_MMIO)) serial (
        .machine_software_irq(peripheral_software_irq),
        .board_n_rst(cause_n_rst), .source_n_rst(peripheral_input_n_rst),
        .reset_active(reset_active), .reset_acknowledge(reset_acknowledge),
        .exempt_snapshot(exempt_snapshot), .watchdog_exempt(watchdog_exempt),
        .reset_observed(reset_observed[PERIPHERAL_PORTS-1:0]),
        .reset_released(reset_released[PERIPHERAL_PORTS-1:0]), .soc_reset_request(soc_reset_request),
        .machine_timer_irq(peripheral_timer_irq), .machine_external_irq(peripheral_external_irq),
`include "soc_connections.vh"
        .bus(peripherals), .external_bus(mmio), .masters(master_requests)
    );

    cpu #(.NUM_HARTS(NUM_HARTS), .RESET_PC(RESET_PC), .NUM_MASTERS(NUM_MASTERS)) CPU (
        .clk(clk), .n_rst(cpu_n_rst), .fabric_n_rst(fabric_n_rst),
        .halt(halted), .ramif(ramif), .masters(masters), .soft_irq(core_software_irq),
        .timer_irq(core_timer_irq), .external_irq(core_external_irq)
    );

`ifdef PRISM_EXTERNAL_MEMORY
    assign dbg_data_out = '0;
    `PRISM_RAM_MODULE RAM (
`include "memory_connections.vh"
        .n_rst(ram_n_rst),
        .ramif(physical_ramif)
    );
`else
    `PRISM_RAM_MODULE #(.MEM_INIT_FILE(MEM_INIT_FILE), .LAT(RAM_LAT)) RAM (
        .clk(clk),
        .n_rst(ram_n_rst),
        .ramif(physical_ramif),
        .dbg_addr(dbg_addr),
        .dbg_write(dbg_write),
        .dbg_data_in(dbg_data_in),
        .dbg_data_out(dbg_data_out)
    );

`endif

    // A bridge restart or watchdog expiry re-enters ROM initialization at +0x40.
    // ROM rechecks the retained header and initializes application state
    // before calling main; valid restarts preserve UART state. The overlay clears
    // when the restart entry is requested. Other ROM reads remain unchanged.
    // The fixed offset is asserted by the ROM linker and checked in simulation.
    localparam logic [31:0] RESTART_PC = memory_map_pkg::BOOT_ROM_BASE + 32'h40;
    localparam logic [31:0] RESTART_LUI = ((RESTART_PC + 32'h800) & 32'hfffff000) | 32'h000002b7; // lui t0, %hi(RESTART_PC)
    localparam logic [31:0] RESTART_JALR = {RESTART_PC[11:0], 5'd5, 3'b000, 5'd0, 7'b1100111}; // jalr x0, %lo(RESTART_PC)(t0)
    logic restart_redirect_active;
    logic restart_response_selected;
    if (`PRISM_HAS_RESET_SOURCE || ENABLE_APP_RESTART) begin : watchdog_application_restart
        (* ASYNC_REG = "TRUE" *) logic [1:0] request_sync;
        (* ASYNC_REG = "TRUE" *) logic [1:0] hold_sync;
        always_ff @(posedge clk or negedge cause_n_rst) begin
            if (!cause_n_rst) begin
                request_sync <= 2'b00;
                hold_sync <= 2'b00;
                restart_redirect_active <= 1'b0;
            end
            else begin
                request_sync <= {request_sync[0], soc_reset_request};
                hold_sync <= {hold_sync[0], cpu_hold};
                if (request_sync[1]) begin
                    restart_redirect_active <= 1'b1;
                end
                else if (romif.valid && romif.address == 32'h40) begin
                    restart_redirect_active <= 1'b0;
                end
                else if (hold_sync[1] && !restart_redirect_active) begin
                    restart_redirect_active <= RESTART_APPLICATION;
                end
            end
        end
    end
    else begin : no_application_restart
        always_comb restart_redirect_active = 0;
    end

    assign rom_storageif.valid = romif.valid;
    assign rom_storageif.operation = romif.operation;
    assign rom_storageif.address = romif.address;
    assign rom_storageif.write_data = romif.write_data;
    assign rom_storageif.byte_enable = romif.byte_enable;
    assign romif.complete = rom_storageif.complete;
    assign romif.error = rom_storageif.error;

    // Select the overlay from the presented request so both same-edge and
    // multi-cycle ROM targets return the restart jump at completion.
    assign restart_response_selected = restart_redirect_active &&
        romif.valid && romif.address == 0;

    assign romif.read_data = restart_response_selected ?
        {RESTART_JALR, RESTART_LUI} : rom_storageif.read_data;

    // ROM contents load once from BOOT_ROM_INIT_FILE.
    `PRISM_ROM_MODULE #(.INIT_FILE(BOOT_ROM_INIT_FILE)) ROM (
        .clk(clk), .n_rst(rom_n_rst), .ramif(rom_storageif)
    );

    // Internal devices and the optional external MMIO port share one router.
    `PRISM_SYSTEM_BUS_MODULE #(.ENABLE_MMIO(ENABLE_MMIO || `PRISM_INTERNAL_MMIO_ENABLED)) bus (
        .clk(clk), .n_rst(bus_n_rst), .fabric(ramif),
        .physical_ramif(physical_ramif), .romif(romif), .test_port(test_port), .mmio(cpu_mmio)
    );
endmodule
