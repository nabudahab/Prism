`timescale 1ns/1ps

// Combinational Singlecycle branch resolver with exhaustive input stimulus.
// Checks all 64 combinations of funct3, zero, neg and overflow, including
// reserved funct3 encodings 2 and 3.
// Run: make sim verification/configs/singlecycle.toml BENCH=branch_control_tb.sv
module branch_control_tb;
    logic [2:0] funct3;
    logic zero;
    logic neg;
    logic overflow;
    logic taken;
    int checks = 0;

    branch_control DUT (
        .funct3(funct3),
        .zero(zero),
        .neg(neg),
        .overflow(overflow),
        .taken(taken)
    );

    initial begin
        for (int f = 0; f < 8; f++) begin
            for (int z = 0; z < 2; z++) begin
                for (int n = 0; n < 2; n++) begin
                    for (int v = 0; v < 2; v++) begin
                        logic expected;
                        funct3 = 3'(f);
                        zero = 1'(z);
                        neg = 1'(n);
                        overflow = 1'(v);
                        case (funct3)
                            3'd0: begin
                                expected = zero;
                            end

                            3'd1: begin
                                expected = !zero;
                            end

                            3'd4: begin
                                expected = neg ^ overflow;
                            end

                            3'd5: begin
                                expected = !(neg ^ overflow);
                            end

                            3'd6: begin
                                expected = !zero;
                            end

                            3'd7: begin
                                expected = zero;
                            end

                            default: begin
                                expected = 1'b0;
                            end
                        endcase
                        #1;
                        assert (taken === expected)
                        else begin
                            $fatal(1, "funct3=%0d zero=%b neg=%b overflow=%b: got %b expected %b",
                                funct3, zero, neg, overflow, taken, expected);
                        end
                        checks++;
                    end
                end
            end
        end

        $display("PASS: %0d branch_control combinations checked", checks);
        $finish;
    end
endmodule
