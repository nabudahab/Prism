`ifndef ALU
`define ALU
`include "alu_if.vh"
`include "core_uarch_pkg.vh"

// Combinational RV32 integer ALU implementing this core's alu_if.vh. One adder
// serves ADD, SUB, SLT, SLTU and the AMO MIN/MAX comparisons.
module alu (
    alu_if.alu aluif
);
    import core_uarch_pkg::*;

    logic subtract;
    logic [31:0] adder_b;
    logic [32:0] sum; // bit 32 is the carry out
    logic signed_overflow;
    logic less_signed;
    logic less_unsigned;
    logic amo_compare; // MIN/MAX family; constant zero without A

    assign amo_compare = A_EXTENSION && (aluif.op == ALU_MIN || aluif.op == ALU_MAX ||
        aluif.op == ALU_MINU || aluif.op == ALU_MAXU);
    // Subtraction computes port_a + ~port_b + 1.
    assign subtract = aluif.op == ALU_SUB || aluif.op == ALU_SLT || aluif.op == ALU_SLTU || amo_compare;
    assign adder_b = subtract ? ~aluif.port_b : aluif.port_b;
    assign sum = {1'b0, aluif.port_a} + {1'b0, adder_b} + 33'(subtract);
    // Operands with equal signs whose sum has the other sign.
    assign signed_overflow = aluif.port_a[31] == adder_b[31] && sum[31] != aluif.port_a[31];
    assign less_signed = sum[31] ^ signed_overflow;
    // A subtraction without borrow sets the carry out.
    assign less_unsigned = !sum[32];

    always_comb begin
        aluif.overflow = 1'b0;
        case(aluif.op)
            ALU_SLL: begin
                aluif.port_out = aluif.port_a << aluif.port_b[4:0];
            end

            ALU_SRL: begin
                aluif.port_out = aluif.port_a >> aluif.port_b[4:0];
            end

            ALU_SRA: begin
                aluif.port_out = $unsigned($signed(aluif.port_a) >>> aluif.port_b[4:0]);
            end

            // Signed branch comparison combines the SUB sign with overflow;
            // SLT/SLTU below instead return a Boolean in result bit 0.
            ALU_ADD, ALU_SUB: begin
                aluif.port_out = sum[31:0];
                aluif.overflow = signed_overflow;
            end

            ALU_AND: begin
                aluif.port_out = aluif.port_a & aluif.port_b;
            end

            ALU_OR: begin
                aluif.port_out = aluif.port_a | aluif.port_b;
            end

            ALU_XOR: begin
                aluif.port_out = aluif.port_a ^ aluif.port_b;
            end

            ALU_SLT: begin
                aluif.port_out = {31'b0, less_signed};
            end

            ALU_SLTU: begin
                aluif.port_out = {31'b0, less_unsigned};
            end

            default: begin
                aluif.port_out = 0;
            end
        endcase

        // AMO operations, built only with A. port_a holds the loaded memory
        // value and port_b holds rs2.
        if (A_EXTENSION) begin
            case (aluif.op)
                ALU_MIN: begin
                    aluif.port_out = less_signed ? aluif.port_a : aluif.port_b;
                end

                ALU_MAX: begin
                    aluif.port_out = less_signed ? aluif.port_b : aluif.port_a;
                end

                ALU_MINU: begin
                    aluif.port_out = less_unsigned ? aluif.port_a : aluif.port_b;
                end

                ALU_MAXU: begin
                    aluif.port_out = less_unsigned ? aluif.port_b : aluif.port_a;
                end

                ALU_PASS_B: begin
                    aluif.port_out = aluif.port_b;
                end

                default: begin
                    ;
                end
            endcase
        end
        aluif.zero = ~|aluif.port_out;
        aluif.neg = aluif.port_out[31];
    end
endmodule
`endif
