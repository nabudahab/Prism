// Core wrapper for riscv-formal: rvfi_tile.sv with an unconstrained fabric and
// unconstrained interrupts. Yosys's own Verilog frontend reads this file after
// riscv-formal's rvfi_macros.vh; read_slang reads everything below it.
//
// The solver chooses every fetched word, load value, wait cycle and interrupt
// level, so a proof covers every program and every memory timing up to the
// check's cycle bound. Fabric beats complete without errors.
module rvfi_wrapper (
    input clock,
    input reset,
    `RVFI_OUTPUTS
    `RVFI_BUS_OUTPUTS
);
    localparam LANES = `RISCV_FORMAL_NRET;

    (* keep *) wire instruction_read;
    (* keep *) wire [31:0] instruction_address;
    (* keep *) rand reg instruction_wait;
    (* keep *) rand reg [63:0] instruction_data;
    (* keep *) wire data_read;
    (* keep *) wire data_write;
    (* keep *) wire [31:0] data_address;
    (* keep *) wire [63:0] data_write_data;
    (* keep *) wire [7:0] data_mask;
    (* keep *) rand reg data_wait;
    (* keep *) rand reg [63:0] data_read_data;
    (* keep *) rand reg soft_irq;
    (* keep *) rand reg timer_irq;
    (* keep *) rand reg external_irq;

    rvfi_tile tile (
        .clk(clock),
        .n_rst(!reset),
        .soft_irq(soft_irq),
        .timer_irq(timer_irq),
        .external_irq(external_irq),
        .instruction_read(instruction_read),
        .instruction_address(instruction_address),
        .instruction_wait(instruction_wait),
        .instruction_error(1'b0),
        .instruction_data(instruction_data),
        .data_read(data_read),
        .data_write(data_write),
        .data_address(data_address),
        .data_write_data(data_write_data),
        .data_mask(data_mask),
        .data_wait(data_wait),
        .data_error(1'b0),
        .data_read_data(data_read_data),
        .rvfi_valid(rvfi_valid),
        .rvfi_order(rvfi_order),
        .rvfi_insn(rvfi_insn),
        .rvfi_trap(rvfi_trap),
        .rvfi_halt(rvfi_halt),
        .rvfi_intr(rvfi_intr),
        .rvfi_rs1_addr(rvfi_rs1_addr),
        .rvfi_rs2_addr(rvfi_rs2_addr),
        .rvfi_rs1_rdata(rvfi_rs1_rdata),
        .rvfi_rs2_rdata(rvfi_rs2_rdata),
        .rvfi_rd_addr(rvfi_rd_addr),
        .rvfi_rd_wdata(rvfi_rd_wdata),
        .rvfi_pc_rdata(rvfi_pc_rdata),
        .rvfi_pc_wdata(rvfi_pc_wdata),
        .rvfi_mem_addr(rvfi_mem_addr),
        .rvfi_mem_rmask(rvfi_mem_rmask),
        .rvfi_mem_wmask(rvfi_mem_wmask),
        .rvfi_mem_rdata(rvfi_mem_rdata),
        .rvfi_mem_wdata(rvfi_mem_wdata)
    );
    assign rvfi_mode = {LANES{2'd3}}; // machine mode
    assign rvfi_ixl = {LANES{2'd1}}; // 32-bit registers

`ifdef RISCV_FORMAL_BUS
    // Channel 0 is the instruction channel, channel 1 the data channel. Each
    // event is one completed beat.
    assign rvfi_bus_valid = {(data_read || data_write) && !data_wait, instruction_read && !instruction_wait};
    assign rvfi_bus_insn = 2'b01;
    assign rvfi_bus_data = 2'b10;
    assign rvfi_bus_fault = 2'b00;
    assign rvfi_bus_addr = {data_address, instruction_address};
    assign rvfi_bus_rmask = {data_read ? data_mask : 8'h00, 8'hff};
    assign rvfi_bus_wmask = {data_write ? data_mask : 8'h00, 8'h00};
    assign rvfi_bus_rdata = {data_read_data, instruction_data};
    assign rvfi_bus_wdata = {data_write_data, 64'd0};
`endif

`ifdef PRISM_FORMAL_MAX_WAIT
    // Liveness needs a fabric that answers, with at most this many wait cycles
    // in a row, and a program without WFI, which sleeps until an interrupt.
    reg [3:0] instruction_waits = 0;
    reg [3:0] data_waits = 0;
    integer lane;
    localparam [31:0] WFI = 32'h10500073;

    always @(posedge clock) begin
        instruction_waits <= instruction_read && instruction_wait ? instruction_waits + 4'd1 : 4'd0;
        data_waits <= (data_read || data_write) && data_wait ? data_waits + 4'd1 : 4'd0;
        assume (instruction_waits <= `PRISM_FORMAL_MAX_WAIT && data_waits <= `PRISM_FORMAL_MAX_WAIT);
        for (lane = 0; lane < LANES; lane = lane + 1) begin
            assume (!rvfi_valid[lane] || rvfi_insn[32*lane +: 32] != WFI);
        end
    end
`endif
endmodule
