// Two instruction-access-fault trials execute a runner-built ROM handler that
// saves architectural MEPC/MCAUSE/MTVAL into RAM. Trial 0 jumps to FAULT_PC;
// trial 1 jumps to the first address past RAM. A debug host supplies the target,
// resets CPU state before handoff, then reads the signature through the RAM
// debug port. An accepting external target checks peripheral isolation.
// Run: make sim configs/base.toml BENCH=system_tb CASE=instruction_access_fault
localparam logic [31:0] FAULT_ADDRESS = trial == 0 ? FAULT_PC :
    memory_map_pkg::RAM_BASE + soc_config_pkg::RAM_BYTES;
logic clk = 0;
logic n_rst = 0;
bit case_done = 0;
assign done[1 + trial] = case_done;
memory_port_if debug_bus();
mmio_if external_bus();
logic debug_control = 0;
logic debug_write = 0;
logic [soc_config_pkg::RAM_DEBUG_ADDR_W-1:0] debug_word = 0;
wire [31:0] debug_data;
logic [31:0] observed[4];
logic halted;
assign debug_bus.valid = debug_write;
assign debug_bus.operation = memory_bus_pkg::MEMORY_WRITE;
assign debug_bus.address = memory_map_pkg::RAM_BASE;
assign debug_bus.write_data = {32'b0, FAULT_ADDRESS};
assign debug_bus.byte_enable = 8'h0f;
assign external_bus.ready = 1;
assign external_bus.error = 0;
assign external_bus.read_data = 64'hffffffff_ffffffff; // two illegal .word 0xffffffff
always #5 begin
    clk = !clk;
end
system #(.MEM_INIT_FILE(""), .BOOT_ROM_INIT_FILE(FAULT_ROM_INIT_FILE), .ENABLE_MMIO(1)) DUT (
    .clk(clk), .n_rst(n_rst), .test_port(debug_bus), .halted(halted), .mmio(external_bus),
    .dbg_addr(debug_word), .dbg_write(1'b0), .dbg_data_in('0), .dbg_data_out(debug_data),
    `include "soc_default_connections.vh"
    .soft_irq(1'b0), .timer_irq(1'b0), .external_irq(1'b0), .RESTART_APPLICATION(1'b0)
);
`define S2_FAULT_DUT system_tb.directed.fault_trials[trial].instruction_access_fault.DUT
always @(posedge clk) begin
    if (n_rst && !debug_control && !case_done) begin
        assert (!external_bus.valid && !`S2_FAULT_DUT.peripherals.valid) else begin
            $fatal(1, "Instruction fault reached a peripheral");
        end
    end
end
initial begin
    assert (FAULT_ROM_INIT_FILE != "") else begin
        $fatal(1, "Supply the instruction-access-fault ROM image");
    end
    repeat (4) begin
        @(negedge clk);
    end
    debug_control = 1;
    n_rst = 1;
    wait (`S2_FAULT_DUT.bus_n_rst);
    @(negedge clk);
    debug_write = 1;
    do begin
        @(negedge clk);
    end while (!debug_bus.complete);
    assert (debug_bus.complete && !debug_bus.error) else begin
        $fatal(1, "Fault target setup failed at RAM_BASE");
    end
    @(posedge clk);
    @(negedge clk);
    debug_write = 0;
    // Reset starts the ROM program from the beginning with the target word installed.
    n_rst = 0;
    debug_control = 0;
    repeat (4) begin
        @(negedge clk);
    end
    n_rst = 1;
    wait (halted);
    for (int word_index = 0; word_index < 4; word_index++) begin
        debug_word = soc_config_pkg::RAM_DEBUG_ADDR_W'(word_index);
        repeat (2) begin
            @(negedge clk);
        end
        observed[word_index] = debug_data;
    end
    assert (observed[0] == FAULT_ADDRESS && observed[1] == 1 &&
        observed[2] == FAULT_ADDRESS && observed[3] == 1) else begin
        $fatal(1, "Instruction fault expected PC/value=%h cause=1; observed PC=%h cause=%h value=%h signature=%h",
            FAULT_ADDRESS, observed[0], observed[1], observed[2], observed[3]);
    end
    $display("PASS instruction access fault architectural CSR signature at %h", FAULT_ADDRESS);
    case_done = 1;
end
initial begin
    #100000;
    if (!case_done) begin
        $fatal(1, "Instruction fault timeout address=%h", FAULT_ADDRESS);
    end
end
`undef S2_FAULT_DUT
