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
// peripheral bank. clk clocks the fabric and memory; ASYNC_PERIPHERALS selects
// peripheral_clk for devices. Hart h runs on clk, or with ASYNC_TILES[h] on
// tile_clk[h] with source reset tile_n_rst[h]; supply both for every such hart,
// including when its clock equals clk. Peripheral bank device d runs on the bank
// clock, or with ASYNC_DEVICES[d] on private_clk[d] with source reset
// private_n_rst[d]; the generated bank crosses its registers and interrupt, and
// its master port crosses below. cpu receives separate tile/fabric
// resets, per-hart IRQ levels and the peripheral master ports after their
// clock crossings. Board/bridge resets assert together across the MMIO
// crossing. The board-domain sequencer snapshots watchdog EXEMPT, resets
// selected blocks and releases the tiles after every target, the fabric
// included, releases. SEPARATE_BOARD_RESET preserves watchdog control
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

    // With zero, peripherals use clk/n_rst behind mmio_register.sv. With one, supply both
    // peripheral clock/reset inputs, including when their clocks equal clk.
    parameter bit ASYNC_PERIPHERALS = 0,

    // Harts whose tiles run on tile_clk[h] through a tile_fabric_cdc crossing.
    parameter logic [NUM_HARTS-1:0] ASYNC_TILES = '0,

    // Devices, in bank order, that run on private_clk[d].
    parameter logic [`PRISM_PERIPHERAL_PORTS-1:0] ASYNC_DEVICES = '0,
    parameter int RAM_LAT = 1,

    // Bridge restart opt-in; installed reset sources always enable the ROM overlay.
    parameter bit ENABLE_APP_RESTART = 0,
    parameter bit SEPARATE_BOARD_RESET = 0
)(
    input logic clk,
    input logic n_rst,
    input tri0 peripheral_clk,
    input tri0 peripheral_n_rst,
    input tri0 [NUM_HARTS-1:0] tile_clk,
    input tri0 [NUM_HARTS-1:0] tile_n_rst,
    input tri0 [`PRISM_PERIPHERAL_PORTS-1:0] private_clk,
    input tri0 [`PRISM_PERIPHERAL_PORTS-1:0] private_n_rst,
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
    logic [NUM_HARTS-1:0] hart_software_irq;
    logic [NUM_HARTS-1:0] hart_timer_irq;
    logic [NUM_HARTS-1:0] hart_external_irq;

    // ROM restart overlay (below); cpu reports each hart's restart-entry fetch.
    localparam logic [31:0] RESTART_PC = memory_map_pkg::BOOT_ROM_BASE + 32'h40;
    localparam logic [31:0] RESTART_LUI = ((RESTART_PC + 32'h800) & 32'hfffff000) | 32'h000002b7; // lui t0, %hi(RESTART_PC)
    localparam logic [31:0] RESTART_JALR = {RESTART_PC[11:0], 5'd5, 3'b000, 5'd0, 7'b1100111}; // jalr x0, %lo(RESTART_PC)(t0)
    logic restart_redirect_active;
    logic restart_response_selected;
    logic [NUM_HARTS-1:0] restart_entry_fetched; // hart's instruction beat at RESTART_PC completes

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

    // Tile reset leaves: one on clk for the same-clock harts, then one per
    // ASYNC_TILES hart on its own clock, in hart order.
    localparam int CPU_BLOCKS = 1 + $countones(ASYNC_TILES);
    logic [CPU_BLOCKS-1:0] cpu_observed;
    logic [CPU_BLOCKS-1:0] cpu_released;
    logic [NUM_HARTS-1:0] hart_n_rst;
    wire device_clk = ASYNC_PERIPHERALS ? peripheral_clk : clk;
    wire peripheral_input_n_rst = ASYNC_PERIPHERALS ? peripheral_n_rst : n_rst;
    wire cause_n_rst = SEPARATE_BOARD_RESET ? board_n_rst : peripheral_input_n_rst;
    wire tile_input_n_rst = &(tile_n_rst | ~ASYNC_TILES);
    wire private_input_n_rst = &(private_n_rst | ~ASYNC_DEVICES);
    wire sequence_n_rst = cause_n_rst && n_rst && peripheral_input_n_rst && tile_input_n_rst &&
        private_input_n_rst;

    // The sequencer runs on device_clk. With several clocks, the last reset to
    // release can come from another one.
    logic sequencer_n_rst;
    if (ASYNC_PERIPHERALS || ASYNC_TILES != 0 || ASYNC_DEVICES != 0) begin : sequence_crossing
        soc_reset_leaf sequencer_reset (
            .clk(device_clk), .source_n_rst(sequence_n_rst), .board_n_rst(sequence_n_rst), .hold_reset(1'b0),
            .n_rst(sequencer_n_rst), .observed(), .released()
        );
    end
    else begin : sequence_same_clock
        assign sequencer_n_rst = sequence_n_rst;
    end

    soc_reset_controller #(.BLOCKS(PERIPHERAL_PORTS + 5), .CPU_BLOCKS(CPU_BLOCKS),
        .EXEMPT_WORDS(EXEMPT_WORDS)) soc_reset (
        .clk(device_clk), .board_n_rst(sequencer_n_rst), .request(soc_reset_request),
        .exempt(watchdog_exempt), .observed(reset_observed), .released(reset_released),
        .cpu_observed(cpu_observed), .cpu_released(cpu_released),
        .exempt_snapshot(exempt_snapshot), .reset_active(reset_active), .cpu_hold(cpu_hold),
        .acknowledge(reset_acknowledge)
    );

    soc_reset_leaf tile_reset (
        .clk(clk), .source_n_rst(n_rst), .board_n_rst(cause_n_rst), .hold_reset(cpu_hold),
        .n_rst(cpu_n_rst), .observed(cpu_observed[0]), .released(cpu_released[0])
    );
    for (genvar hart = 0; hart < NUM_HARTS; hart++) begin : tile_resets
        if (ASYNC_TILES[hart]) begin : tile_domain
            // Witness position of this leaf among the async harts.
            localparam int BLOCK = 1 + $countones(ASYNC_TILES & ((NUM_HARTS'(1) << hart) - 1'b1));
            soc_reset_leaf tile_reset (
                .clk(tile_clk[hart]), .source_n_rst(tile_n_rst[hart]), .board_n_rst(cause_n_rst),
                .hold_reset(cpu_hold), .n_rst(hart_n_rst[hart]), .observed(cpu_observed[BLOCK]),
                .released(cpu_released[BLOCK])
            );
        end
        else begin : clk_domain
            assign hart_n_rst[hart] = 1'b1;
        end
    end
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
    // ASYNC_TILES harts take the source levels instead, and cpu samples them
    // with two flops on that hart's tile clock.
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

    for (genvar hart = 0; hart < NUM_HARTS; hart++) begin : hart_interrupts
        if (ASYNC_TILES[hart]) begin : tile_domain
            assign hart_software_irq[hart] = soft_irq | peripheral_software_irq[hart];
            assign hart_timer_irq[hart] = timer_irq | peripheral_timer_irq;
            assign hart_external_irq[hart] = external_irq | peripheral_external_irq;
        end
        else begin : clk_domain
            assign hart_software_irq[hart] = core_software_irq[hart];
            assign hart_timer_irq[hart] = core_timer_irq;
            assign hart_external_irq[hart] = core_external_irq;
        end
    end

    memory_port_if ramif(), physical_ramif(), romif(), rom_storageif();
    mmio_if cpu_mmio(), peripherals();
    if (ASYNC_PERIPHERALS) begin : peripheral_crossing
        mmio_cdc bridge (.cpu(cpu_mmio), .peripheral_clk(peripheral_clk),
            .peripheral_n_rst(device_n_rst), .peripheral(peripherals));
    end
    else begin : same_clock_peripherals
        // The register stage keeps the fabric's request decode and the devices'
        // register enables in separate clock cycles.
        mmio_register stage (.host(cpu_mmio), .n_rst(device_n_rst), .device(peripherals));
    end

    // Bus masters in the peripheral bank, such as a DMA, are mmio_if.vh hosts
    // in their device's clock domain; the fabric is their device in clk. With
    // no master the one array element stays idle.
    localparam int NUM_MASTERS = `PRISM_NUM_MASTERS;
    localparam int MASTER_PORTS = NUM_MASTERS > 0 ? NUM_MASTERS : 1;
    localparam logic [MASTER_PORTS-1:0][31:0] MASTER_DEVICES = `PRISM_MASTER_DEVICES; // bank index of each master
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
        else if (ASYNC_PERIPHERALS || ASYNC_DEVICES[MASTER_DEVICES[master]]) begin : crossing
            // mmio_cdc names its sides for the MMIO direction. Here the
            // master, on its device's clock, is the bridge's cpu side and the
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

    soc_peripherals #(.NUM_HARTS(NUM_HARTS), .ENABLE_SERIAL(ENABLE_SERIAL), .ENABLE_EXTERNAL(ENABLE_MMIO),
        .ASYNC_DEVICES(ASYNC_DEVICES)) serial (
        .private_clk(private_clk), .private_n_rst(private_n_rst),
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

    cpu #(.NUM_HARTS(NUM_HARTS), .RESET_PC(RESET_PC), .NUM_MASTERS(NUM_MASTERS),
        .ASYNC_TILES(ASYNC_TILES)) CPU (
        .clk(clk), .n_rst(cpu_n_rst), .fabric_n_rst(fabric_n_rst),
        .tile_clk(tile_clk), .tile_n_rst(hart_n_rst),
        .halt(halted), .ramif(ramif), .masters(masters), .soft_irq(hart_software_irq),
        .timer_irq(hart_timer_irq), .external_irq(hart_external_irq),
        .watch_fetch_address(RESTART_PC), .watch_fetched(restart_entry_fetched)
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
    // before calling main; valid restarts preserve UART state. Every hart
    // starts at offset 0, so the overlay stays until each hart's fetch of the
    // restart entry completes; a hart that reaches +0x40 first cannot remove
    // the jump before a slower hart fetches offset 0. Other ROM reads remain
    // unchanged. The fixed offset is asserted by the ROM linker and checked in
    // simulation. RESTART_PC and the overlay state are declared above cpu,
    // which reports each hart's fetch of the restart entry. n_rst discards an
    // unfinished restart, so a bridge LOAD enters the loader at offset 0.
    if (`PRISM_HAS_RESET_SOURCE || ENABLE_APP_RESTART) begin : watchdog_application_restart
        (* ASYNC_REG = "TRUE" *) logic [1:0] request_sync;
        (* ASYNC_REG = "TRUE" *) logic [1:0] hold_sync;
        logic [NUM_HARTS-1:0] restart_pending; // hart has not fetched the restart entry since arming
        wire restart_n_rst = cause_n_rst && n_rst;
        assign restart_redirect_active = |restart_pending;
        always_ff @(posedge clk or negedge restart_n_rst) begin
            if (!restart_n_rst) begin
                request_sync <= 2'b00;
                hold_sync <= 2'b00;
                restart_pending <= '0;
            end
            else begin
                request_sync <= {request_sync[0], soc_reset_request};
                hold_sync <= {hold_sync[0], cpu_hold};
                if (request_sync[1]) begin
                    restart_pending <= '1;
                end
                else if (|restart_entry_fetched) begin
                    restart_pending <= restart_pending & ~restart_entry_fetched;
                end
                else if (hold_sync[1] && !restart_redirect_active) begin
                    restart_pending <= {NUM_HARTS{RESTART_APPLICATION}};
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
