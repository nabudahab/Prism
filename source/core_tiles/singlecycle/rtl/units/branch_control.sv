// Combinational branch decision from the ALU result flags for instruction
// funct3. The decoder chooses SUB for signed/equality branches and SLTU for
// unsigned ones; taken is meaningful only for a BRANCH opcode.
module branch_control(
    input logic [2:0] funct3,
    input logic zero,
    input logic neg,
    input logic overflow,
    output logic taken
);

    always_comb begin
        taken = 0;
        case (funct3)
            0: begin // BEQ: SUB is zero.
                taken = zero;
            end

            1: begin // BNE: SUB is nonzero.
                taken = !zero;
            end

            4: begin // BLT: signed SUB comparison.
                taken = neg ^ overflow;
            end

            5: begin // BGE: complement of signed less-than.
                taken = !(neg ^ overflow);
            end

            // SLTU returns 1 when rs1 < rs2 unsigned, so zero is clear exactly
            // when BLTU is taken and set exactly when BGEU is taken.
            6: begin // BLTU
                taken = !zero;
            end

            7: begin // BGEU
                taken = zero;
            end

            default: begin
                ;
            end
        endcase
    end
endmodule
