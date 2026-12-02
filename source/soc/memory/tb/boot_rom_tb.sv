`timescale 1ns/1ps
`include "memory_port_if.vh"
`include "soc_config_pkg.vh"

// Boot ROM with its fallback image and a held-command host on a 100 MHz clock.
// Checks capture/consume latency, adjacent identical and changed-address reads,
// fetches, malformed commands (including word-aligned, beat-misaligned reads),
// capture before completion, reset cancellation and the final beat of the
// map-sized ROM (including non-power-of-two capacities). A second ROM,
// initialized from boot_rom_image.dat and receiving the same commands, checks
// image word order within beats 0 and 1, NOP fill at beat 256 and beat 257
// distinct from beat 1; it is instantiated only when the ROM holds beat 257.
// CASE="" runs the transaction and capacity checks.
// Run: make sim source/soc/memory/rom.toml BENCH=boot_rom_tb
module boot_rom_tb #(parameter string CASE = "");
    import memory_bus_pkg::*;
    // Fixture data words, not instructions: beat 0 = {89abcdef, 01234567},
    // beat 1 = {76543210, fedcba98}, beat 257 (word index 0x202) =
    // {c0ffee11, 0badf00d}; every other word is NOP fill.
    function automatic string image_path(input string source_path);
        for (int i = source_path.len() - 1; i >= 0; i--) begin
            if (source_path[i] == "/") begin
                return {source_path.substr(0, i), "boot_rom_image.dat"};
            end
        end
        return "boot_rom_image.dat";
    endfunction

    localparam bit IMAGE_FITS = soc_config_pkg::BOOT_ROM_BYTES >= 258 * 8;
    logic clk = 0;
    logic n_rst = 0;
    memory_port_if bus();
    memory_port_if image_bus();
    logic image_selected = 0; // transfer checks the initialized ROM's response
    logic complete;
    logic error;
    logic [63:0] read_data;
    boot_rom DUT(.clk(clk), .n_rst(n_rst), .ramif(bus));
    always #5 clk = !clk;

    assign image_bus.valid = bus.valid;
    assign image_bus.operation = bus.operation;
    assign image_bus.address = bus.address;
    assign image_bus.byte_enable = bus.byte_enable;
    assign image_bus.write_data = bus.write_data;
    if (IMAGE_FITS) begin : image_rom
        boot_rom #(.INIT_FILE(image_path(`__FILE__))) IMAGE(.clk(clk), .n_rst(n_rst), .ramif(image_bus));
    end
    else begin : image_rom_absent
        assign image_bus.complete = 0;
        assign image_bus.error = 0;
        assign image_bus.read_data = 0;
    end

    assign complete = image_selected ? image_bus.complete : bus.complete;
    assign error = image_selected ? image_bus.error : bus.error;
    assign read_data = image_selected ? image_bus.read_data : bus.read_data;

    task automatic transfer(input logic [31:0] address, input bit writing,
        input bit bad, input logic [63:0] expected, input bit fetching = 0);
        bus.address = address;
        bus.valid = 1'b1;
        if (writing) begin
            bus.operation = MEMORY_WRITE;
        end
        else if (fetching) begin
            bus.operation = MEMORY_FETCH;
        end
        else begin
            bus.operation = MEMORY_READ;
        end
        #1;
        assert (!complete)
        else begin
            $fatal(1, "ROM responds before capture");
        end
        @(posedge clk);
        assert (!complete)
        else begin
            $fatal(1, "ROM completes on first edge");
        end
        if (!bad) begin
            @(posedge clk);
            assert (!complete)
            else begin
                $fatal(1, "ROM read completes before its memory edge");
            end
        end
        @(posedge clk);
        assert (complete && error == bad && (bad || read_data == expected))
        else begin
            $fatal(1, "ROM completion state/data address=%h", address);
        end
        #1;
    endtask

    initial begin
        assert (CASE == "")
        else begin
            $fatal(1, "Unknown boot_rom CASE %s", CASE);
        end
        bus.valid = 1'b0;
        bus.operation = MEMORY_READ;
        bus.address = 0;
        bus.write_data = 0;
        bus.byte_enable = '1;
        repeat (2) begin
            @(negedge clk);
        end
        n_rst = 1;
        transfer(0, 0, 0, 64'h000000130000006f); // nop; jal x0,0
        transfer(0, 0, 0, 64'h000000130000006f); // nop; jal x0,0
        transfer(8, 0, 0, 64'h0000001300000013); // two nops
        transfer(8, 0, 0, 64'h0000001300000013); // two nops
        transfer(0, 1, 1, 0);
        transfer(1, 0, 1, 0);
        // Word-aligned addresses inside a beat are malformed beat commands.
        transfer(4, 0, 1, 0);
        transfer(12, 0, 1, 0);
        transfer(0, 0, 0, 64'h000000130000006f); // nop; jal x0,0
        bus.valid = 1'b0;
        @(negedge clk);
        bus.valid = 1'b1;
        bus.operation = MEMORY_READ;
        @(posedge clk);
        #1;
        n_rst = 0;
        bus.valid = 1'b0;
        #1;
        assert (!bus.complete)
        else begin
            $fatal(1, "ROM reset leaves a response");
        end
        @(negedge clk);
        n_rst = 1;
        transfer(8, 0, 0, 64'h0000001300000013); // two nops
        // The fallback image fills the final beat with addi x0, x0, 0 (nop).
        transfer(soc_config_pkg::BOOT_ROM_BYTES - 8, 0, 0, 64'h0000001300000013);
        transfer(0, 0, 0, 64'h000000130000006f); // nop; jal x0,0
        transfer(0, 0, 0, 64'h000000130000006f, 1); // fetch: nop; jal x0,0
        transfer(8, 0, 0, 64'h0000001300000013, 1); // fetch: two nops
        if (IMAGE_FITS) begin
            image_selected = 1;
            transfer(0, 0, 0, 64'h89abcdef01234567);
            transfer(8, 0, 0, 64'h76543210fedcba98, 1);
            transfer(256 * 8, 0, 0, 64'h0000001300000013); // two nops
            transfer(257 * 8, 0, 0, 64'hc0ffee110badf00d, 1);
            transfer(257 * 8, 0, 0, 64'hc0ffee110badf00d);
            transfer(8, 0, 0, 64'h76543210fedcba98);
            transfer(4, 0, 1, 0, 1); // beat-misaligned fetch
            image_selected = 0;
        end
        else begin
            $display("SKIP: boot_rom image checks need beat 257; ROM=%0d", soc_config_pkg::BOOT_ROM_BYTES);
        end
        $display("PASS: boot_rom transactions and capacity ROM=%0d", soc_config_pkg::BOOT_ROM_BYTES);
        $finish;
    end
endmodule
