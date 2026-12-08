`include "tile_selection.vh"
`include "cache_fabric_if.vh"
`include "coherent_bus_if.vh"
`include "memory_port_if.vh"
`include "mmio_if.vh"
`include "datapath_report_if.vh"

// Tile/fabric assembly shared by system and the CPU synthesis boundary.
// PRISM_TILE_ARRAY selects the generated cluster; the scalar path serves one hart.
// PRISM_FABRIC_MASTERS connects masters to a fabric that declares master ports;
// on the scalar path that fabric also receives the tile's coherence sideband.
// Every hart starts at RESET_PC. clk clocks tiles and fabric; asynchronous active-low
// n_rst resets tiles and fabric_n_rst resets the fabric. Hold tiles in reset while
// the fabric resets; release the fabric before or with the tiles. soft_irq[h]
// reaches hart h; timer and external IRQs reach all harts. Drive each IRQ with a
// level synchronous to clk; tie unused IRQ inputs low.
// masters carries NUM_MASTERS mmio_if.vh requesters in clk; tie unused requests
// idle, including the sole placeholder when NUM_MASTERS=0. ramif follows
// memory_port_if.vh. halt requires every hart to halt and finish cleanup.
module cpu #(
    parameter int NUM_HARTS = 1,
    parameter logic [31:0] RESET_PC = 0,
    parameter int NUM_MASTERS = 0,
    localparam int MASTER_PORTS = NUM_MASTERS > 0 ? NUM_MASTERS : 1
) (
    input logic clk,
    input logic n_rst,
    input logic fabric_n_rst,
    output logic halt,
    memory_port_if.requester ramif,
    mmio_if.device masters[MASTER_PORTS],
    input logic [NUM_HARTS-1:0] soft_irq,
    input logic timer_irq,
    input logic external_irq
);
`ifndef PRISM_TILE_ARRAY
    if (NUM_HARTS != 1) begin : unsupported_hart_count
        initial begin
            $fatal(1, "cpu requires NUM_HARTS=1");
        end
    end
`endif

    cache_fabric_if cache_bus[NUM_HARTS]();
    datapath_report_if #(.LANES(1)) reports[NUM_HARTS]();
    logic [NUM_HARTS-1:0] halted;
    logic [NUM_HARTS-1:0] flushed;
`ifdef PRISM_TILE_ARRAY
`ifdef PRISM_FABRIC_COHERENT
    coherent_bus_if coherent[NUM_HARTS]();
`endif
    `PRISM_TILE_CLUSTER_MODULE #(.NUM_HARTS(NUM_HARTS), .RESET_PC(RESET_PC)) cluster (
        .clk(clk), .n_rst(n_rst), .cache_bus(cache_bus), .reports(reports),
`ifdef PRISM_FABRIC_COHERENT
        .coherent(coherent),
`endif
        .halted(halted), .flushed(flushed), .soft_irq(soft_irq),
        .timer_irq(timer_irq), .external_irq(external_irq)
    );
`ifdef PRISM_FABRIC_COHERENT
`ifdef PRISM_FABRIC_MASTERS
    `PRISM_FABRIC_MODULE #(.NUM_TILES(NUM_HARTS), .NUM_MASTERS(NUM_MASTERS)) fabric (
        clk, fabric_n_rst, cache_bus, coherent, masters, ramif
    );
`else
    `PRISM_FABRIC_MODULE #(.NUM_TILES(NUM_HARTS)) fabric(clk, fabric_n_rst, cache_bus, coherent, ramif);
`endif
`else
    `PRISM_FABRIC_MODULE #(.NUM_TILES(NUM_HARTS)) fabric(clk, fabric_n_rst, cache_bus, ramif);
`endif
`else
    coherent_bus_if coherent[NUM_HARTS]();
    for (genvar hart = 0; hart < NUM_HARTS; hart++) begin : harts
`ifndef PRISM_FABRIC_MASTERS
        assign coherent[hart].shared = 1'b0;
        assign coherent[hart].upgrade_wait = 1'b0;
        assign coherent[hart].lock_wait = 1'b0;
        assign coherent[hart].snoop_command = coherence_pkg::SNOOP_NONE;
        assign coherent[hart].snoop_address = '0;
`endif
        `PRISM_TILE_MODULE #(.CORE_ID(hart), .HART_ID(hart), .RESET_PC(RESET_PC) `PRISM_TILE_ISA_ARG) tile (
            .clk(clk), .n_rst(n_rst), .soft_irq(soft_irq[hart]),
            .timer_irq(timer_irq), .external_irq(external_irq), .cache_bus(cache_bus[hart]),
            .coherent(coherent[hart]), .report(reports[hart]), .halted(halted[hart]), .flushed(flushed[hart])
        );
    end

`ifdef PRISM_FABRIC_MASTERS
    // A one-tile fabric with master ports drives the tile's coherence sideband.
    `PRISM_FABRIC_MODULE #(.NUM_MASTERS(NUM_MASTERS)) fabric(clk, fabric_n_rst, cache_bus[0], coherent[0], masters, ramif);
`else
    `PRISM_FABRIC_MODULE fabric(clk, fabric_n_rst, cache_bus[0], ramif);
`endif
`endif

`ifndef PRISM_FABRIC_MASTERS
    for (genvar master = 0; master < MASTER_PORTS; master++) begin : unused_masters
        assign masters[master].ready = 1'b0;
        assign masters[master].error = 1'b0;
        assign masters[master].read_data = '0;
    end
`endif

    assign halt = &(halted & flushed);
endmodule
