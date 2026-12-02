`timescale 1ns/1ps
`include "riscv_pkg.vh"
`include "memory_bus_pkg.vh"
`include "memory_port_if.vh"
`include "soc_config_pkg.vh"
`include "memory_map_pkg.vh"

// Independent RAM fixtures use 100 MHz clocks and active-low asynchronous reset.
// CASE="": initialized storage, captured commands and map-sized capacity run together.
// CASE="storage": initialization word order, masks, neighbors, last beat and debug
// reads held between sampling edges.
// CASE="transactions": latency, captured-payload stability, same-address transfers and
// whole-mask writes across reset; live requests deliberately change. Reset
// trials sweep capture through execution edges, full/partial masks and subcycle pulses,
// with no completion from reset assertion through the local reset's release.
// CASE="capacity": physical debug loading and readback at both RAM endpoints,
// visibility through the bus, and write suppression outside reset or RAM.
// LAT=1/2/7/15/16: read/write completion timing for both self-contained cases.
// Case files beside this bench use ram_tb_<case>.svh.
// Run: make sim source/soc/memory/bram.toml BENCH=ram_tb
module ram_tb #(
    parameter int LAT = 7,
    parameter string CASE = ""
);
    function automatic string image_path(input string source_path);
        for (int i = source_path.len() - 1; i >= 0; i--) begin
            if (source_path[i] == "/") begin
                return {source_path.substr(0, i), "ram_init.dat"};
            end
        end
        return "ram_init.dat";
    endfunction

    wire [2:0] done;
    if (CASE == "" || CASE == "storage") begin : storage
        `include "ram_tb_storage.svh"
    end
    else begin : storage_inactive
        assign done[0] = 1;
    end

    if (CASE == "" || CASE == "transactions") begin : transactions
        `include "ram_tb_transactions.svh"
    end
    else begin : transactions_inactive
        assign done[1] = 1;
    end

    if (CASE == "" || CASE == "capacity") begin : capacity
        `include "ram_tb_capacity.svh"
    end
    else begin : capacity_inactive
        assign done[2] = 1;
    end

    initial begin
        assert (CASE == "" || CASE == "storage" || CASE == "transactions" || CASE == "capacity")
            else begin
                $fatal(1, "FAIL: unknown RAM CASE %s", CASE);
            end
        wait (&done);
        $display("PASS: ram_tb CASE=%s LAT=%0d RAM=%0d",
            CASE == "" ? "directed" : CASE, LAT, soc_config_pkg::RAM_BYTES);
        $finish;
    end
endmodule
