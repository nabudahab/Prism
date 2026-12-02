`timescale 1ns/1ps
`include "forward_if.vh"

// forwarding with a directed fixture: independent GPR operand matches in both
// MEM/WB arrangements, MEM priority, WB fallback, x0, five-bit index
// comparison (without E, x16-x31 never match x0-x15) and grants that ignore
// producer values, zero included. forwarded_operand applies each grant to
// check the EX operand it selects.
// Run: make sim configs/base.toml BENCH=source/core_tiles/base/tb/units/forwarding_tb.sv
module forwarding_tb;
    import riscv_pkg::*;
    import core_uarch_pkg::*;
    import datapath_packets_pkg::*;

    if (1) begin : forwarding
        bit done = 1'b0;

        forward_if fif();
        forwarding DUT(fif);
        register_indices_t registers;
        bypass_source_t mem_source;
        bypass_source_t wb_source;
        assign fif.registers=registers;
        assign fif.mem_source=mem_source;
        assign fif.wb_source=wb_source;

        // The saved operands differ from every producer value, so a grant
        // that falls back to them is visible in the selected EX operand.
        localparam word_t SAVED_A = 32'h5a5a_0001;
        localparam word_t SAVED_B = 32'h5a5a_0002;

        task automatic expect_operands(input forward_grants_t grant_a,
            input forward_grants_t grant_b,
            input word_t expected_a,
            input word_t expected_b);
            word_t operand_a;
            word_t operand_b;
            operand_a = forwarded_operand(grant_a, SAVED_A, mem_source.value, wb_source.value);
            operand_b = forwarded_operand(grant_b, SAVED_B, mem_source.value, wb_source.value);
            assert(operand_a === expected_a && operand_b === expected_b)
            else begin
                $fatal(1,"Forwarded operands A=%08x B=%08x, expected %08x/%08x",
                    operand_a, operand_b, expected_a, expected_b);
            end
        endtask
        initial begin
            // Start with no producer, then add WB and a younger matching MEM candidate.
            // Availability and nonzero destination qualify each grant independently.
            registers='{rd:'0,rs1:5'd7,rs2:5'd9};
            mem_source='0;
            wb_source='0;
            #1;
            assert(fif.grant_A.saved && fif.grant_B.saved)
            else begin
                $fatal(1,"RF fallback");
            end

            wb_source='{available:1'b1,destination:5'd7,value:32'd1};
            #1;
            assert(fif.grant_A.writeback && fif.grant_B.saved)
            else begin
                $fatal(1,"WB match");
            end

            mem_source='{available:1'b1,destination:5'd7,value:32'd2};
            #1;
            assert(fif.grant_A.memory && !fif.grant_A.writeback)
            else begin
                $fatal(1,"Youngest MEM priority");
            end

            mem_source.available=0;
            #1;
            assert(fif.grant_A.writeback)
            else begin
                $fatal(1,"Unavailable MEM/load excluded");
            end

            registers.rs1=0;
            wb_source.destination=0;
            #1;
            assert(fif.grant_A.saved)
            else begin
                $fatal(1,"x0 excluded");
            end

            // Split the consumers across WB/MEM, then collide both producers on rs2.
            // The younger available MEM candidate wins and WB remains the fallback.
            registers.rs1=7;
            registers.rs2=9;
            wb_source='{available:1'b1,destination:5'd7,value:32'd3};
            mem_source='{available:1'b1,destination:5'd9,value:32'd4};
            #1;
            assert(fif.grant_A.writeback && fif.grant_B.memory)
            else begin
                $fatal(1,"Independent rs1/rs2 sources");
            end

            wb_source.destination=9;
            #1;
            assert(fif.grant_A.saved && fif.grant_B.memory && !fif.grant_B.writeback)
            else begin
                $fatal(1,"rs2 MEM priority");
            end

            mem_source.available=0;
            #1;
            assert(fif.grant_B.writeback)
            else begin
                $fatal(1,"rs2 WB fallback");
            end

            registers.rs1=0;
            registers.rs2=0;
            mem_source.available=1;
            mem_source.destination=0;
            wb_source.destination=0;
            #1;
            assert(fif.grant_A.saved && fif.grant_B.saved)
            else begin
                $fatal(1,"Neither producer may override x0");
            end

            // MEM on rs1 and WB on rs2 match independently: a MEM grant on
            // one operand leaves the other operand's WB match in place.
            registers='{rd:'0,rs1:5'd5,rs2:5'd6};
            mem_source='{available:1'b1,destination:5'd5,value:32'h0000_00a5};
            wb_source='{available:1'b1,destination:5'd6,value:32'h0000_00b6};
            #1;
            assert(fif.grant_A.memory && !fif.grant_A.writeback && !fif.grant_A.saved &&
                fif.grant_B.writeback && !fif.grant_B.memory && !fif.grant_B.saved)
            else begin
                $fatal(1,"MEM on rs1 with independent WB on rs2: A=%b B=%b",
                    fif.grant_A, fif.grant_B);
            end
            expect_operands(fif.grant_A, fif.grant_B, 32'h0000_00a5, 32'h0000_00b6);

            // A zero producer value is still forwarded; the saved operand
            // holds a distinct value so a fallback is visible.
            mem_source.value=32'd0;
            wb_source.value=32'd0;
            #1;
            assert(fif.grant_A.memory && fif.grant_B.writeback)
            else begin
                $fatal(1,"Zero-valued MEM/WB producers must still be granted: A=%b B=%b",
                    fif.grant_A, fif.grant_B);
            end
            expect_operands(fif.grant_A, fif.grant_B, 32'd0, 32'd0);

            registers.rs2=5;
            #1;
            assert(fif.grant_A.memory && fif.grant_B.memory)
            else begin
                $fatal(1,"Zero-valued MEM producer on both operands: A=%b B=%b",
                    fif.grant_A, fif.grant_B);
            end
            expect_operands(fif.grant_A, fif.grant_B, 32'd0, 32'd0);

            // Indices compare on all five bits: x23 (10111) and x7 (00111)
            // differ only in bit 4, x16 and x0 likewise.
            if (!E_EXTENSION) begin
                for (int high = 16; high < 32; high++) begin
                    regidx_t upper;
                    regidx_t lower;
                    upper = regidx_t'(high);
                    lower = regidx_t'(high - 16);
                    mem_source='{available:1'b1,destination:upper,value:32'h1111_1111};
                    wb_source='{available:1'b1,destination:upper,value:32'h2222_2222};
                    registers='{rd:'0,rs1:lower,rs2:lower};
                    #1;
                    assert(fif.grant_A.saved && fif.grant_B.saved)
                    else begin
                        $fatal(1,"x%0d producer matched x%0d consumer: A=%b B=%b",
                            high, high - 16, fif.grant_A, fif.grant_B);
                    end

                    mem_source.available=0;
                    #1;
                    assert(fif.grant_A.saved && fif.grant_B.saved)
                    else begin
                        $fatal(1,"WB x%0d matched x%0d consumer: A=%b B=%b",
                            high, high - 16, fif.grant_A, fif.grant_B);
                    end

                    mem_source='{available:1'b1,destination:lower,value:32'h1111_1111};
                    wb_source='{available:1'b1,destination:lower,value:32'h2222_2222};
                    registers='{rd:'0,rs1:upper,rs2:upper};
                    #1;
                    assert(fif.grant_A.saved && fif.grant_B.saved)
                    else begin
                        $fatal(1,"x%0d producer matched x%0d consumer: A=%b B=%b",
                            high - 16, high, fif.grant_A, fif.grant_B);
                    end

                    mem_source.available=0;
                    #1;
                    assert(fif.grant_A.saved && fif.grant_B.saved)
                    else begin
                        $fatal(1,"WB x%0d matched x%0d consumer: A=%b B=%b",
                            high - 16, high, fif.grant_A, fif.grant_B);
                    end

                    // The same upper index still matches itself.
                    wb_source.destination=upper;
                    #1;
                    assert(fif.grant_A.writeback && fif.grant_B.writeback)
                    else begin
                        $fatal(1,"WB x%0d must match itself: A=%b B=%b",
                            high, fif.grant_A, fif.grant_B);
                    end
                end
            end

            $display("CASE: Base single MEM/WB producer priority and exclusions");
            done = 1'b1;
        end
    end

    initial begin
        wait (forwarding.done);
        $display("PASS: forwarding_tb: every directed case");
        $finish;
    end
endmodule
