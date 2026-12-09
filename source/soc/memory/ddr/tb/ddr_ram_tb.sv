`include "memory_port_if.vh"

// Drives router requests and a delayed external controller on a shared clock.
// Checks data and fetch routing, byte enables, rejected operations and reset.
// Run: make sim source/soc/memory/ddr/component.toml
module ddr_ram_tb;
    import memory_bus_pkg::*;
    bit clk;
    logic n_rst;
    memory_port_if ramif();
    logic mem_n_rst;
    logic mem_valid;
    logic mem_write;
    logic [31:0] mem_address;
    logic [7:0] mem_byte_enable;
    logic [63:0] mem_write_data;
    logic mem_complete;
    logic mem_error;
    logic [63:0] mem_read_data;
    ddr_ram dut (.*);
    always #5 clk = !clk;

    initial begin
        n_rst = 0;
        mem_complete = 0;
        mem_error = 0;
        ramif.valid = 1;
        ramif.address = 32'h1fff_fff8;
        ramif.write_data = 64'h11223344_aabbccdd;
        ramif.byte_enable = 8'h96;
        mem_read_data = 64'hfedcba98_76543210;
        for (int op = 0; op < 4; op++) begin
            ramif.operation = memory_operation_t'(op);
            @(negedge clk);
            n_rst = 1;
            #1;
            if (ramif.operation == MEMORY_INVALID) begin
                assert (!mem_valid && ramif.complete && ramif.error) else $fatal(1, "reserved operation");
            end
            else begin
                assert (mem_valid && mem_n_rst && !ramif.complete && mem_address == ramif.address &&
                        mem_write == (ramif.operation == MEMORY_WRITE) && mem_byte_enable == ramif.byte_enable &&
                        mem_write_data == ramif.write_data) else $fatal(1, "command");
                @(negedge clk);
                mem_complete = 1;
                mem_error = op == 0;
                #1;
                assert (ramif.complete && ramif.error == mem_error &&
                        ramif.read_data == mem_read_data) else $fatal(1, "response");
            end
            @(negedge clk);
            n_rst = 0;
            #1;
            assert (!ramif.complete && !mem_valid && !mem_n_rst) else $fatal(1, "reset");
            mem_complete = 0;
            mem_error = 0;
        end
        $display("PASS ddr_ram_tb");
        $finish;
    end
endmodule
