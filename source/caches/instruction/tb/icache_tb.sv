`timescale 1ns/1ps
`include "icache_uarch_pkg.vh"
`include "icache_if.vh"
`include "cache_fabric_if.vh"

// Independent icache instances use address-derived memory models. The adjacent
// icache_tb_<case>.svh files implement directed, a direct-mapped eight-byte-line
// fixture; geometry, parameterised trials of associativity and line size; and
// defer, lookups that leave the port with defer_ready high.
// The final PASS line names the cases and geometry trials that ran.
// Run: make sim source/caches/instruction/component.toml BENCH=icache_tb
module icache_tb;
    import riscv_pkg::*;
    import icache_uarch_pkg::*;

    `include "icache_tb_hit.svh"

    // Geometry trial key, (INDEX_W, WAYS, LINE_BYTES): 0 (2,1,16), 1 (2,2,8),
    // 2 (1,2,32), 3 (2,4,16), 4 (1,8,64), 5 (3,4,64), 6 the manifest geometry.
    localparam int TRIALS = 7;

    function automatic int trial_index_w(input int trial);
        case (trial)
            0, 1, 3: begin
                return 2;
            end

            2, 4: begin
                return 1;
            end

            5: begin
                return 3;
            end

            default: begin
                return IIDX_W;
            end
        endcase
    endfunction

    function automatic int trial_ways(input int trial);
        case (trial)
            0: begin
                return 1;
            end

            1, 2: begin
                return 2;
            end

            3, 5: begin
                return 4;
            end

            4: begin
                return 8;
            end

            default: begin
                return IWAYS;
            end
        endcase
    endfunction

    function automatic int trial_line_bytes(input int trial);
        case (trial)
            0, 3: begin
                return 16;
            end

            1: begin
                return 8;
            end

            2: begin
                return 32;
            end

            4, 5: begin
                return 64;
            end

            default: begin
                return ILINE_BYTES;
            end
        endcase
    endfunction

    if (1) begin : directed
        `include "icache_tb_directed.svh"
    end

    if (1) begin : geometry
        `include "icache_tb_geometry.svh"
    end

    if (1) begin : defer
        `include "icache_tb_defer.svh"
    end

    initial begin
        wait (directed.done && geometry.done && defer.done);
        $display("PASS: icache_tb ran directed, defer and geometry %s", geometry.trials);
        $finish;
    end
endmodule
