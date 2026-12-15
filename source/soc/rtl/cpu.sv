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
// Every hart starts at RESET_PC. clk clocks the fabric; asynchronous active-low
// fabric_n_rst resets it. Hart h runs on clk with n_rst, or with ASYNC_TILES[h]
// on tile_clk[h] with tile_n_rst[h], through a tile_fabric_cdc.sv crossing
// whose fabric side uses clk and fabric_n_rst. A hart's unused tile_clk and
// tile_n_rst bits may take any value. Hold tiles in reset while the fabric
// resets; release the fabric before or with the tiles. soft_irq[h],
// timer_irq[h] and external_irq[h] reach hart h. Drive them synchronous to clk
// for a same-clock hart; for an ASYNC_TILES hart two tile_clk[h] flops sample
// them, so they may come from any domain. Tie unused IRQ inputs low.
// masters carries NUM_MASTERS mmio_if.vh requesters in clk; tie unused requests
// idle, including the sole placeholder when NUM_MASTERS=0. ramif follows
// memory_port_if.vh. halt, synchronous to clk, requires every hart to halt and
// finish cleanup. watch_fetched[h] is high in each clk cycle that completes
// hart h's instruction beat containing watch_fetch_address. reports[h] is hart
// h's retirement report, with PRISM_RETIREMENT_LANES lanes on every hart.
module cpu #(
    parameter int NUM_HARTS = 1,
    parameter logic [31:0] RESET_PC = 0,
    parameter int NUM_MASTERS = 0,
    parameter logic [NUM_HARTS-1:0] ASYNC_TILES = '0,
    localparam int MASTER_PORTS = NUM_MASTERS > 0 ? NUM_MASTERS : 1
) (
    input logic clk,
    input logic n_rst,
    input logic fabric_n_rst,
    input logic [NUM_HARTS-1:0] tile_clk,
    input logic [NUM_HARTS-1:0] tile_n_rst,
    output logic halt,
    memory_port_if.requester ramif,
    mmio_if.device masters[MASTER_PORTS],
    input logic [NUM_HARTS-1:0] soft_irq,
    input logic [NUM_HARTS-1:0] timer_irq,
    input logic [NUM_HARTS-1:0] external_irq,
    input logic [31:0] watch_fetch_address,
    output logic [NUM_HARTS-1:0] watch_fetched
);
`ifndef PRISM_TILE_ARRAY
    if (NUM_HARTS != 1) begin : unsupported_hart_count
        initial begin
            $fatal(1, "cpu requires NUM_HARTS=1");
        end
    end
`endif

    // The fabric drives the coherence sideband: a coherent array fabric, or a
    // scalar fabric with master ports. Otherwise tiles see no peer.
`ifdef PRISM_TILE_ARRAY
`ifdef PRISM_FABRIC_COHERENT
    localparam bit SIDEBAND = 1;
`else
    localparam bit SIDEBAND = 0;
`endif
`else
`ifdef PRISM_FABRIC_MASTERS
    localparam bit SIDEBAND = 1;
`else
    localparam bit SIDEBAND = 0;
`endif
`endif

    // tile_bus and tile_coherent face each tile in its own clock; cache_bus
    // and coherent face the fabric in clk. Same-clock harts join them by wires.
    cache_fabric_if tile_bus[NUM_HARTS]();
    cache_fabric_if cache_bus[NUM_HARTS]();
    coherent_bus_if tile_coherent[NUM_HARTS]();
    coherent_bus_if coherent[NUM_HARTS]();
    datapath_report_if #(.LANES(`PRISM_RETIREMENT_LANES)) reports[NUM_HARTS]();
    logic [NUM_HARTS-1:0] hart_clk;
    logic [NUM_HARTS-1:0] hart_n_rst;
    logic [NUM_HARTS-1:0] hart_soft_irq;
    logic [NUM_HARTS-1:0] hart_timer_irq;
    logic [NUM_HARTS-1:0] hart_external_irq;
    logic [NUM_HARTS-1:0] halted; // in each hart's clock
    logic [NUM_HARTS-1:0] flushed; // in each hart's clock
    logic [NUM_HARTS-1:0] stopped; // halted && flushed, in clk

    for (genvar hart = 0; hart < NUM_HARTS; hart++) begin : hart_links
        assign watch_fetched[hart] = cache_bus[hart].instruction_read && !cache_bus[hart].instruction_wait &&
            cache_bus[hart].instruction_address[31:3] == watch_fetch_address[31:3];

        if (ASYNC_TILES[hart]) begin : crossing
            // Tile-reset witness for the fabric half: set asynchronously by
            // tile_n_rst, cleared two clk edges after its release.
            (* ASYNC_REG = "TRUE" *) logic [1:0] tile_reset_sync;
            (* ASYNC_REG = "TRUE" *) logic [1:0] soft_irq_sync;
            (* ASYNC_REG = "TRUE" *) logic [1:0] timer_irq_sync;
            (* ASYNC_REG = "TRUE" *) logic [1:0] external_irq_sync;
            (* ASYNC_REG = "TRUE" *) logic [1:0] halt_sync;
            logic tile_stopped; // halted && flushed, registered on tile_clk before crossing

            always_ff @(posedge clk or negedge tile_n_rst[hart]) begin
                if (!tile_n_rst[hart]) begin
                    tile_reset_sync <= 2'b11;
                end
                else begin
                    tile_reset_sync <= {tile_reset_sync[0], 1'b0};
                end
            end

            always_ff @(posedge tile_clk[hart] or negedge tile_n_rst[hart]) begin
                if (!tile_n_rst[hart]) begin
                    soft_irq_sync <= 2'b00;
                    timer_irq_sync <= 2'b00;
                    external_irq_sync <= 2'b00;
                    tile_stopped <= 1'b0;
                end
                else begin
                    tile_stopped <= halted[hart] && flushed[hart];
                    soft_irq_sync <= {soft_irq_sync[0], soft_irq[hart]};
                    timer_irq_sync <= {timer_irq_sync[0], timer_irq[hart]};
                    external_irq_sync <= {external_irq_sync[0], external_irq[hart]};
                end
            end

            always_ff @(posedge clk or negedge n_rst) begin
                if (!n_rst) begin
                    halt_sync <= 2'b00;
                end
                else begin
                    halt_sync <= {halt_sync[0], tile_stopped};
                end
            end

            assign hart_clk[hart] = tile_clk[hart];
            assign hart_n_rst[hart] = tile_n_rst[hart];
            assign hart_soft_irq[hart] = soft_irq_sync[1];
            assign hart_timer_irq[hart] = timer_irq_sync[1];
            assign hart_external_irq[hart] = external_irq_sync[1];
            assign stopped[hart] = halt_sync[1];

            tile_fabric_cdc #(.COHERENT(SIDEBAND)) bridge (
                .clk(clk), .n_rst(fabric_n_rst), .tile_in_reset(tile_reset_sync[1]),
                .tile_clk(tile_clk[hart]), .tile_n_rst(tile_n_rst[hart]),
                .tile_bus(tile_bus[hart]), .tile_coherent(tile_coherent[hart]),
                .fabric_bus(cache_bus[hart]), .fabric_coherent(coherent[hart])
            );
        end
        else begin : same_clock
            assign hart_clk[hart] = clk;
            assign hart_n_rst[hart] = n_rst;
            assign hart_soft_irq[hart] = soft_irq[hart];
            assign hart_timer_irq[hart] = timer_irq[hart];
            assign hart_external_irq[hart] = external_irq[hart];
            assign stopped[hart] = halted[hart] && flushed[hart];

            assign cache_bus[hart].instruction_read = tile_bus[hart].instruction_read;
            assign cache_bus[hart].instruction_address = tile_bus[hart].instruction_address;
            assign cache_bus[hart].data_read = tile_bus[hart].data_read;
            assign cache_bus[hart].data_write = tile_bus[hart].data_write;
            assign cache_bus[hart].data_address = tile_bus[hart].data_address;
            assign cache_bus[hart].data_write_data = tile_bus[hart].data_write_data;
            assign cache_bus[hart].data_mask = tile_bus[hart].data_mask;
            assign tile_bus[hart].instruction_wait = cache_bus[hart].instruction_wait;
            assign tile_bus[hart].instruction_data = cache_bus[hart].instruction_data;
            assign tile_bus[hart].instruction_error = cache_bus[hart].instruction_error;
            assign tile_bus[hart].data_wait = cache_bus[hart].data_wait;
            assign tile_bus[hart].data_error = cache_bus[hart].data_error;
            assign tile_bus[hart].data_read_data = cache_bus[hart].data_read_data;

            if (SIDEBAND) begin : sideband
                assign coherent[hart].request = tile_coherent[hart].request;
                assign coherent[hart].snoop_response = tile_coherent[hart].snoop_response;
                assign coherent[hart].snoop_line = tile_coherent[hart].snoop_line;
                assign coherent[hart].lock = tile_coherent[hart].lock;
                assign coherent[hart].lock_address = tile_coherent[hart].lock_address;
                assign tile_coherent[hart].shared = coherent[hart].shared;
                assign tile_coherent[hart].upgrade_wait = coherent[hart].upgrade_wait;
                assign tile_coherent[hart].snoop_command = coherent[hart].snoop_command;
                assign tile_coherent[hart].snoop_address = coherent[hart].snoop_address;
                assign tile_coherent[hart].lock_wait = coherent[hart].lock_wait;
            end
            else begin : no_peer
                assign tile_coherent[hart].shared = 1'b0;
                assign tile_coherent[hart].upgrade_wait = 1'b0;
                assign tile_coherent[hart].lock_wait = 1'b0;
                assign tile_coherent[hart].snoop_command = coherence_pkg::SNOOP_NONE;
                assign tile_coherent[hart].snoop_address = '0;
            end
        end
    end

`ifdef PRISM_TILE_ARRAY
    `PRISM_TILE_CLUSTER_MODULE #(.NUM_HARTS(NUM_HARTS), .RESET_PC(RESET_PC)) cluster (
        .clk(hart_clk), .n_rst(hart_n_rst), .cache_bus(tile_bus), .reports(reports),
`ifdef PRISM_FABRIC_COHERENT
        .coherent(tile_coherent),
`endif
        .halted(halted), .flushed(flushed), .soft_irq(hart_soft_irq),
        .timer_irq(hart_timer_irq), .external_irq(hart_external_irq)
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
    for (genvar hart = 0; hart < NUM_HARTS; hart++) begin : harts
        `PRISM_TILE_MODULE #(.CORE_ID(hart), .HART_ID(hart), .RESET_PC(RESET_PC) `PRISM_TILE_ISA_ARG) tile (
            .clk(hart_clk[hart]), .n_rst(hart_n_rst[hart]), .soft_irq(hart_soft_irq[hart]),
            .timer_irq(hart_timer_irq[hart]), .external_irq(hart_external_irq[hart]), .cache_bus(tile_bus[hart]),
            .coherent(tile_coherent[hart]), .report(reports[hart]), .halted(halted[hart]), .flushed(flushed[hart])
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

    assign halt = &stopped;
endmodule
